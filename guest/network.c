#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <event2/buffer.h>
#include <event2/bufferevent.h>
#include <event2/listener.h>
#include <event2/event.h>
#include <linux/netfilter_ipv4.h>
#include <linux/vm_sockets.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <unistd.h>
#include "network.h"
#include "stream.h"

static const struct sockaddr_vm host = {
    .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = SL_NETWORK
};

struct endpoint {
    struct bufferevent *io;
    struct endpoint *peer;
    int eof;
    int connected;
};

struct target {
    struct event_base *loop;
    struct sockaddr_storage address;
    socklen_t size;
    int lease;
};

struct pending {
    struct target *target;
    struct endpoint *ends;
    int64_t deadline;
    int delay;
};

static void release(struct endpoint *side) {
    bufferevent_free(side->io);
    bufferevent_free(side->peer->io);
    free(side < side->peer ? side : side->peer);
}

static void transfer(struct bufferevent *io, void *ctx) {
    struct endpoint *side = ctx;
    struct evbuffer *out = bufferevent_get_output(side->peer->io);
    evbuffer_add_buffer(out, bufferevent_get_input(io));
    if (evbuffer_get_length(out) >= 262144) bufferevent_disable(io, EV_READ);
}

static void drained(struct bufferevent *io, void *ctx) {
    struct endpoint *side = ctx;
    if (!side->connected) return;
    if (!side->peer->eof) {
        bufferevent_enable(side->peer->io, EV_READ);
    } else if (!evbuffer_get_length(bufferevent_get_output(io))) {
        shutdown(bufferevent_getfd(io), SHUT_WR);
        if (side->eof && !evbuffer_get_length(bufferevent_get_output(side->peer->io))) release(side);
    }
}

static void status(struct bufferevent *io, short events, void *ctx) {
    struct endpoint *side = ctx;
    if (events & (BEV_EVENT_ERROR | BEV_EVENT_TIMEOUT)) {
        release(side);
    } else if (events & BEV_EVENT_CONNECTED) {
        side->connected = 1;
        drained(io, side);
    } else if (events & BEV_EVENT_EOF) {
        transfer(io, side);
        side->eof = 1;
        bufferevent_disable(io, EV_READ);
        drained(side->peer->io, side->peer);
    }
}

static int64_t microseconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int quiet(int fd) {
    char byte;
    return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == EAGAIN;
}

static void connect_container(int fd, short events, void *ctx);

static void check_client(int fd, short events, void *ctx) {
    struct pending *pending = ctx;
    uint8_t check = SL_TCP_CHECK;
    if (fd < 0) {
        int client = bufferevent_getfd(pending->ends[0].io);
        int64_t left = pending->deadline - microseconds();
        if (left > 0 && quiet(pending->target->lease) && quiet(client) && write(client, &check, 1) == 1 &&
            !event_base_once(pending->target->loop, client, EV_READ, check_client, pending,
                             &(struct timeval){.tv_usec = left})) return;
    } else if ((events & EV_READ) && read(fd, &check, 1) == 1 && check == SL_TCP_CHECK) {
        return connect_container(-1, 0, pending);
    }
    release(pending->ends);
    free(pending);
}

static void connect_container(int fd, short events, void *ctx) {
    struct pending *pending = ctx;
    struct target *target = pending->target;
    struct endpoint *ends = pending->ends;
    int64_t left = pending->deadline - microseconds();
    int error = 0;
    socklen_t size = sizeof(error);
    int client = bufferevent_getfd(ends[0].io);
    if (left <= 0 || !quiet(target->lease) || !quiet(client)) goto fail;
    if (fd < 0) {
        fd = socket(target->address.ss_family, SOCK_STREAM | SOCK_NONBLOCK, 0);
        if (fd < 0) goto fail;
        if (connect(fd, (struct sockaddr *)&target->address, target->size)) error = errno;
        if (error == EINPROGRESS) {
            if (!event_base_once(target->loop, fd, EV_WRITE, connect_container, pending,
                                 &(struct timeval){.tv_usec = left})) return;
            goto fail;
        }
    } else if ((events & EV_TIMEOUT) || getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)) {
        goto fail;
    }
    if (!error) {
        if (bufferevent_setfd(ends[1].io, fd)) goto fail;
        fd = -1;
        ends[1].connected = 1;
        uint8_t ready = SL_TCP_READY;
        if (bufferevent_enable(ends[0].io, EV_READ) || bufferevent_enable(ends[1].io, EV_READ) ||
            write(client, &ready, 1) != 1) goto fail;
        free(pending);
        return;
    }
    if (error == ECONNREFUSED && pending->delay < left) {
        struct timeval wait = {.tv_usec = pending->delay};
        if (pending->delay < 32000) pending->delay *= 2;
        if (!event_base_once(target->loop, -1, EV_TIMEOUT, check_client, pending, &wait)) {
            close(fd);
            return;
        }
    }
fail:
    if (fd >= 0) close(fd);
    release(ends);
    free(pending);
}

static void accept_stream(struct evconnlistener *listener, int fd, struct sockaddr *address, int size, void *ctx) {
    (void)listener;
    if (address->sa_family == AF_VSOCK &&
        (size != sizeof(struct sockaddr_vm) || ((struct sockaddr_vm *)address)->svm_cid != VMADDR_CID_HOST)) {
        close(fd);
        return;
    }
    struct target *target = ctx;
    struct sl_request request = {.version = 2, .operation = SL_CONNECT};
    if (target->address.ss_family == AF_VSOCK) {
        struct sockaddr_in dst;
        socklen_t len = sizeof(dst);
        if (getsockopt(fd, SOL_IP, SO_ORIGINAL_DST, &dst, &len) ||
            dst.sin_addr.s_addr != htonl(0xc00002fe)) {
            close(fd);
            return;
        }
        request.port = dst.sin_port;
    }
    struct endpoint *ends = calloc(2, sizeof(*ends));
    if (!ends) { close(fd); return; }
    for (int i = 0; i < 2; ++i) {
        ends[i].peer = &ends[1-i];
        ends[i].connected = !i;
        ends[i].io = bufferevent_socket_new(target->loop, i ? -1 : fd, BEV_OPT_CLOSE_ON_FREE);
        if (!ends[i].io) {
            if (i) bufferevent_free(ends[0].io);
            else close(fd);
            free(ends);
            return;
        }
        bufferevent_setcb(ends[i].io, transfer, drained, status, &ends[i]);
        if (address->sa_family != AF_VSOCK) bufferevent_enable(ends[i].io, EV_READ | EV_WRITE);
    }
    if (address->sa_family == AF_VSOCK) {
        struct pending *pending = malloc(sizeof(*pending));
        if (!pending) return release(ends);
        *pending = (struct pending){target, ends, microseconds() + SL_TCP_WAIT_MS * 1000, 2000};
        return check_client(-1, 0, pending);
    }
    if (bufferevent_socket_connect(ends[1].io, (struct sockaddr *)&target->address, target->size) ||
        (request.port && bufferevent_write(ends[1].io, &request, sizeof(request)))) release(ends);
}

static void control(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    (void)listener;
    const char *path = ctx;
    if (size == sizeof(struct sockaddr_vm) && ((struct sockaddr_vm *)addr)->svm_cid == VMADDR_CID_HOST && !fork()) {
        if (dup2(fd, STDOUT_FILENO) < 0 || syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
        signal(SIGCHLD, SIG_DFL);
        execl(path, path, NULL);
        _exit(1);
    }
    close(fd);
}

static int bind_service(struct event_base *loop, unsigned port, evconnlistener_cb accept, void *context) {
    struct sockaddr_vm local = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = port};
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    return fd >= 0 && !bind(fd, (struct sockaddr *)&local, sizeof(local)) &&
        evconnlistener_new(loop, accept, context, LEV_OPT_CLOSE_ON_EXEC, 256, fd);
}

struct engine_stream {
    struct sl_stream stream;
    struct event *events[SL_EVENTS];
    unsigned enabled;
    bool connected;
};

static void close_engine(struct engine_stream *client) {
    for (unsigned i = 0; i < SL_EVENTS; ++i)
        if (client->events[i]) event_free(client->events[i]);
    close(client->stream.wire);
    if (client->stream.local >= 0) close(client->stream.local);
    free(client);
}

static void engine_update(int fd, short flags, void *context) {
    (void)fd;
    (void)flags;
    struct engine_stream *client = context;
    struct sl_stream *s = &client->stream;
    if (!client->connected) {
        ssize_t n = sl_receive(s);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
        if (n <= 0 || s->wire_eof || s->got_fin) return close_engine(client);
        if (!s->buffered) return;
        struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = "/run/docker.sock"};
        if (connect(s->local, (struct sockaddr *)&address, sizeof(address))) return close_engine(client);
        client->connected = true;
    }
    unsigned next = sl_pump(s);
    if (!next) return close_engine(client);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        unsigned bit = 1 << i;
        if (!((client->enabled ^ next) & bit)) continue;
        if (next & bit) {
            if (event_add(client->events[i], NULL)) return close_engine(client);
        } else event_del(client->events[i]);
    }
    client->enabled = next;
}

static void accept_engine(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    (void)listener;
    if (size != sizeof(struct sockaddr_vm) || ((struct sockaddr_vm *)addr)->svm_cid != VMADDR_CID_HOST) {
        close(fd);
        return;
    }
    struct engine_stream *client = calloc(1, sizeof(*client));
    if (!client) { close(fd); return; }
    client->stream.wire = fd;
    client->stream.local = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (client->stream.local < 0) return close_engine(client);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        int target = i < SL_LOCAL_READ ? fd : client->stream.local;
        short mask = i % 2 ? EV_WRITE : EV_READ;
        client->events[i] = event_new(ctx, target, mask | EV_PERSIST, engine_update, client);
        if (!client->events[i]) return close_engine(client);
    }
    client->enabled = 1 << SL_WIRE_READ;
    if (event_add(client->events[SL_WIRE_READ], NULL)) close_engine(client);
}

static int relay(void) {
    struct event_base *loop = event_base_new();
    signal(SIGCHLD, SIG_IGN);
    if (!loop || !bind_service(loop, 2376, control, "/sbin/shutdown") ||
        !bind_service(loop, 2377, control, "/sbin/idle") ||
        !bind_service(loop, 2375, accept_engine, loop)) {
        perror("engine relay");
        return 1;
    }
    return event_base_dispatch(loop);
}

static int gateway(void) {
    struct target target = {.loop = event_base_new(), .size = sizeof(host)};
    memcpy(&target.address, &host, sizeof(host));
    struct sockaddr_in local = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(0xc00002fe), .sin_port = htons(SL_NETWORK)
    };
    umask(0077);
    if (target.loop && sl_routes(target.loop)) perror("direct TCP routes");
    if (!target.loop || !evconnlistener_new_bind(target.loop, accept_stream, &target,
            LEV_OPT_REUSEABLE, 256, (struct sockaddr *)&local, sizeof(local))) {
        perror("host gateway");
        return 1;
    }
    return event_base_dispatch(target.loop);
}

static int proxy_error(const char *message) {
    dprintf(3, "1\n%s: %s\n", message, strerror(errno));
    return 1;
}

static const char *option(char **args, const char *key) {
    while (*args) {
        if (!strcmp(*args, key)) return args[1];
        ++args;
    }
    return NULL;
}

static void stop(int sig) {
    (void)sig;
    _exit(0);
}

static int publish(char **args) {
    const char *protocol = option(args, "-proto");
    const char *ip = option(args, "-container-ip");
    const char *port = option(args, "-container-port");
    struct sockaddr_storage bound;
    socklen_t len = sizeof(bound);
    int udp = protocol && !strcmp(protocol, "udp");
    if (!protocol || (!udp && strcmp(protocol, "tcp")) || !ip || !port ||
        getsockname(4, (struct sockaddr *)&bound, &len)) {
        execv("/usr/bin/docker-proxy", args);
        return proxy_error("exec docker-proxy");
    }
    struct sl_request request = {.version = udp ? 2 : SL_TCP_VERSION};
    if (bound.ss_family == AF_INET) {
        struct sockaddr_in *v4 = (void *)&bound;
        if (v4->sin_addr.s_addr != INADDR_ANY && v4->sin_addr.s_addr != htonl(INADDR_LOOPBACK))
            return execv("/usr/bin/docker-proxy", args);
        request.operation = udp ? SL_UDP4 : SL_TCP4;
        request.port = v4->sin_port;
    } else {
        struct sockaddr_in6 *v6 = (void *)&bound;
        if (!IN6_IS_ADDR_UNSPECIFIED(&v6->sin6_addr) && !IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr))
            return execv("/usr/bin/docker-proxy", args);
        request.operation = udp ? SL_UDP6 : SL_TCP6;
        request.port = v6->sin6_port;
    }
    struct target target = {.loop = event_base_new()};
    int p = atoi(port);
    if (!target.loop || p <= 0 || p > 65535 || evutil_parse_sockaddr_port(ip, (struct sockaddr *)&target.address,
            &(int){sizeof(target.address)}) < 0)
        return proxy_error("invalid container address");
    if (target.address.ss_family == AF_INET) {
        ((struct sockaddr_in *)&target.address)->sin_port = htons(p);
        target.size = sizeof(struct sockaddr_in);
    } else {
        ((struct sockaddr_in6 *)&target.address)->sin6_port = htons(p);
        target.size = sizeof(struct sockaddr_in6);
    }
    if (!udp) {
        int vm = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK, 0);
        struct sockaddr_vm local = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = VMADDR_PORT_ANY};
        len = sizeof(local);
        if (vm < 0 || bind(vm, (struct sockaddr *)&local, len) || getsockname(vm, (struct sockaddr *)&local, &len) ||
            !evconnlistener_new(target.loop, accept_stream, &target, 0, 256, vm) ||
            evutil_make_socket_nonblocking(4) || !evconnlistener_new(target.loop, accept_stream, &target, 0, 256, 4))
            return proxy_error("listen for published port");
        request.service = htonl(local.svm_port);
        if (target.address.ss_family == AF_INET)
            request.direct = htonl(sl_route((struct sockaddr_in *)&target.address));
    }
    int lease = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct timeval timeout = {.tv_sec = 5};
    char reply;
    if (lease < 0 || setsockopt(lease, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        connect(lease, (const struct sockaddr *)&host, sizeof(host)) ||
        write(lease, &request, sizeof(request)) != sizeof(request) || read(lease, &reply, 1) != 1)
        return proxy_error("contact Mac port service");
    if (reply != 0) {
        errno = EADDRINUSE;
        return proxy_error("bind Mac loopback");
    }
    target.lease = lease;
    if (udp && sl_datagrams(target.loop, lease, (struct sockaddr *)&target.address, target.size))
        return proxy_error("listen for datagrams");
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    if (write(3, "0\n", 2) != 2) return 1;
    close(3);
    return event_base_dispatch(target.loop);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc == 2 && !strcmp(argv[1], "relay")) return relay();
    return argc == 1 ? gateway() : publish(argv);
}
