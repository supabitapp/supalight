#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <event2/buffer.h>
#include <event2/bufferevent.h>
#include <event2/listener.h>
#include <event2/event.h>
#include <fcntl.h>
#include <json-c/json.h>
#include <limits.h>
#include <linux/netfilter_ipv4.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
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

static const struct sockaddr_un engine = {.sun_family = AF_UNIX, .sun_path = "/run/docker.sock"};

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

enum phase { DORMANT, STARTING, RUNNING, FAILED };

struct supervisor {
    struct event_base *loop;
    char **args;
    enum phase phase;
    pid_t daemon;
    pid_t probe;
    int owner;
};

static void control(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    (void)listener;
    if (size == sizeof(struct sockaddr_vm) && ((struct sockaddr_vm *)addr)->svm_cid == VMADDR_CID_HOST) {
        if (ctx) {
            struct supervisor *s = ctx;
            s->owner = fd;
            event_base_loopbreak(s->loop);
            return;
        } else if (!fork()) {
            if (dup2(fd, STDOUT_FILENO) < 0 || syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
            execl("/sbin/idle", "idle", NULL);
            _exit(1);
        }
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
    const struct sockaddr_un *target;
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
    if (client->target) {
        ssize_t n = sl_receive(s);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
        if (n <= 0 || s->wire_eof || s->got_fin) return close_engine(client);
        if (!s->buffered) return;
        if (connect(s->local, (const struct sockaddr *)client->target, sizeof(*client->target))) return close_engine(client);
        client->target = NULL;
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
    if (size != sizeof(struct sockaddr_vm) || ((struct sockaddr_vm *)addr)->svm_cid != VMADDR_CID_HOST) {
        close(fd);
        return;
    }
    struct engine_stream *client = calloc(1, sizeof(*client));
    if (!client) { close(fd); return; }
    struct event_base *loop = evconnlistener_get_base(listener);
    client->target = ctx;
    client->stream.wire = fd;
    client->stream.local = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (client->stream.local < 0) return close_engine(client);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        int target = i < SL_LOCAL_READ ? fd : client->stream.local;
        short mask = i % 2 ? EV_WRITE : EV_READ;
        client->events[i] = event_new(loop, target, mask | EV_PERSIST, engine_update, client);
        if (!client->events[i]) return close_engine(client);
    }
    client->enabled = 1 << SL_WIRE_READ;
    if (event_add(client->events[SL_WIRE_READ], NULL)) close_engine(client);
}

static void reap(int sig, short events, void *ctx) {
    (void)sig;
    (void)events;
    struct supervisor *s = ctx;
    int status;
    pid_t pid;
    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        if (pid == s->daemon) {
            s->daemon = 0;
        } else if (pid == s->probe) {
            s->probe = 0;
            if (WIFEXITED(status) && !WEXITSTATUS(status)) {
                s->phase = RUNNING;
                continue;
            }
            fprintf(stderr, "Docker did not answer its startup ping\n");
        } else {
            continue;
        }
        s->phase = FAILED;
        event_base_loopbreak(s->loop);
        return;
    }
}

static void activate(int fd, short events, void *ctx) {
    (void)events;
    struct supervisor *s = ctx;
    if (unlink("/run/docker.waiting")) goto fail;
    s->phase = STARTING;
    s->daemon = fork();
    if (!s->daemon) {
        char pid[32];
        snprintf(pid, sizeof(pid), "%d", getpid());
        if (dup2(fd, 3) < 0 || syscall(SYS_close_range, 4, ~0U, 0) ||
            setenv("LISTEN_FDS", "1", 1) || setenv("LISTEN_PID", pid, 1)) _exit(1);
        signal(SIGPIPE, SIG_DFL);
        execvp(*s->args, s->args);
        perror("start dockerd");
        _exit(1);
    }
    close(fd);
    if (s->daemon < 0) goto fail;
    s->probe = fork();
    if (!s->probe) {
        if (syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
        execl("/sbin/idle", "idle", "ready", NULL);
        _exit(1);
    }
    if (s->probe > 0) return;
fail:
    s->phase = FAILED;
    event_base_loopbreak(s->loop);
}

static int64_t stop_timeout(const char *id, json_object *grants) {
    json_object *value;
    if (grants && json_object_object_get_ex(grants, id, &value)) return json_object_get_int64(value);
    char path[128];
    snprintf(path, sizeof(path), "/var/lib/docker/containers/%.64s/config.v2.json", id);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) return 0;
    json_object *data = json_object_from_fd(fd), *config;
    close(fd);
    int64_t seconds = 0;
    if (data && json_object_object_get_ex(data, "Config", &config) &&
        json_object_object_get_ex(config, "StopTimeout", &value) && json_object_is_type(value, json_type_int)) {
        seconds = json_object_get_int64(value);
        if (grants && json_object_object_add(grants, id, json_object_get(value))) json_object_put(value);
    }
    json_object_put(data);
    return seconds;
}

static int64_t container_stop_timeout(json_object *grants) {
    const char *root = "/run/docker/containerd/daemon/io.containerd.runtime.v2.task/moby";
    DIR *tasks = opendir(root);
    if (!tasks) return 0;
    int64_t longest = 0;
    struct dirent *entry;
    while ((entry = readdir(tasks))) {
        const char *id = entry->d_name;
        if (strlen(id) != 64 || strspn(id, "0123456789abcdef") != 64) continue;
        char path[160];
        snprintf(path, sizeof(path), "%s/%.64s/init.pid", root, id);
        FILE *file = fopen(path, "re");
        if (!file) continue;
        int pid;
        int parsed = fscanf(file, "%d", &pid);
        fclose(file);
        if (parsed != 1 || pid < 2 || kill(pid, 0)) continue;
        int64_t seconds = stop_timeout(id, grants);
        if (seconds < 0 || (longest >= 0 && seconds > longest)) longest = seconds;
    }
    closedir(tasks);
    return longest;
}

static int wait_engine(const struct supervisor *s, int fd, int gate, json_object *grants) {
    struct pollfd events[] = {{.fd = fd, .events = POLLIN}, {.fd = gate, .events = POLLIN},
                              {.fd = s->owner, .events = POLLIN}};
    int seconds = s->phase == RUNNING ? 20 : 2;
    int64_t elapsed = 0, limit = 0;
    for (;;) {
        int rc = poll(events, elapsed ? 3 : 1, seconds * 1000);
        if (rc < 0 || events[0].revents) return rc > 0 && (events[0].revents & POLLIN);
        if (events[1].revents) return 0;
        if (events[2].revents) {
            char request;
            ssize_t count = read(events[2].fd, &request, 1);
            if (count < 0 && (errno == EAGAIN || errno == EINTR)) continue;
            if (count == 1 && request == 'F') {
                if (write(gate, "force\n", 6) != 6) return 0;
                return poll(events, 2, 20000) > 0 && (events[0].revents & POLLIN);
            }
            fprintf(stderr, "Shutdown control unavailable\n");
            events[2].fd = -1;
            continue;
        }
        if (s->phase != RUNNING || gate < 0) return 0;
        siginfo_t stopped = {0};
        if (waitid(P_PID, s->daemon, &stopped, WSTOPPED | WNOHANG | WNOWAIT) || stopped.si_pid) return 0;
        elapsed += seconds;
        if (limit <= 0 || limit > elapsed) {
            int64_t next = container_stop_timeout(grants);
            if (limit && next >= 0 && next < elapsed) next = elapsed;
            limit = next;
        }
        if (limit >= 0) {
            int64_t left = limit - (elapsed - 5);
            if (left <= 0) return 0;
            if (left < seconds) seconds = (int)left;
        }
    }
}

static int stop_engine(const struct supervisor *s, int gate) {
    if (s->daemon <= 0) return s->phase == DORMANT;
    struct pollfd p = {.fd = syscall(SYS_pidfd_open, s->daemon, 0), .events = POLLIN};
    if (p.fd < 0 || poll(&p, 1, 0) || syscall(SYS_pidfd_send_signal, p.fd, SIGTERM, NULL, 0)) return 0;
    json_object *grants = json_object_new_object();
    int stopped = wait_engine(s, p.fd, gate, grants);
    json_object_put(grants);
    if (!stopped) {
        fprintf(stderr, "Docker did not stop after TERM\n");
        syscall(SYS_pidfd_send_signal, p.fd, SIGKILL, NULL, 0);
        return 0;
    }
    int status;
    return waitpid(s->daemon, &status, 0) == s->daemon && s->phase == RUNNING &&
        WIFEXITED(status) && !WEXITSTATUS(status);
}

static int finish(struct supervisor *s) {
    const char *state = s->phase == DORMANT ? "dormant" : s->phase == RUNNING ? "running" : "failed";
    if (s->phase == FAILED) fprintf(stderr, "Docker engine or relay stopped unexpectedly\n");
    if (s->probe > 0) kill(s->probe, SIGKILL);
    signal(SIGCHLD, SIG_DFL);
    if (s->owner >= 0) s->owner = dup2(s->owner, STDIN_FILENO);
    syscall(SYS_close_range, 3, ~0U, 0);
    int pair[2];
    pid_t child = -1;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) goto emergency;
    child = fork();
    if (!child) {
        if (dup2(pair[1], STDIN_FILENO) < 0 || syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
        execl("/sbin/shutdown", "shutdown", state, NULL);
        _exit(1);
    }
    close(pair[1]);
    if (child < 0) goto emergency;
    int group = open("/sys/fs/cgroup/cgroup.procs", O_WRONLY | O_CLOEXEC);
    if (group < 0 || write(group, "0", 1) != 1) goto emergency;
    close(group);
    struct pollfd gate = {.fd = pair[0], .events = POLLIN};
    char stop;
    if (poll(&gate, 1, 25000) <= 0 || read(pair[0], &stop, 1) != 1 || stop != 'S') goto emergency;
    int clean = stop_engine(s, pair[0]);
    s->daemon = 0;
    if (write(pair[0], clean ? "1\n" : "0\n", 2) == 2) poll(&gate, 1, 25000);
emergency:
    fprintf(stderr, "Guest cleanup failed, forcing power off\n");
    if (child > 0) kill(child, SIGKILL);
    if (s->daemon > 0) stop_engine(s, -1);
    unlink("/var/lib/supalight/engine-idle");
    sync();
    execl("/sbin/poweroff", "poweroff", "-f", NULL);
    return 1;
}

static int listen_engine(struct supervisor *s) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    char owner[48];
    snprintf(owner, sizeof(owner), "/proc/%d", getpid());
    mode_t mask = umask(0117);
    int bound = fd >= 0 && !bind(fd, (const struct sockaddr *)&engine, sizeof(engine));
    umask(mask);
    if (!bound) return 0;
    if (!listen(fd, INT_MAX) && !event_base_once(s->loop, fd, EV_READ, activate, s, NULL) &&
        !symlink(owner, "/run/docker.waiting")) return 1;
    unlink(engine.sun_path);
    return 0;
}

static int relay(char **args, int aborting) {
    struct supervisor s = {.loop = event_base_new(), .args = args, .phase = FAILED, .owner = -1};
    struct event *children = s.loop ? evsignal_new(s.loop, SIGCHLD, reap, &s) : NULL;
    if (!children || event_add(children, NULL)) return finish(&s);
    if (args[1]) {
        if (!listen_engine(&s)) return 2;
        s.phase = DORMANT;
    } else {
        s.daemon = atoi(*args);
        siginfo_t info = {0};
        if (s.daemon <= 0 || waitid(P_PID, s.daemon, &info, WEXITED | WNOHANG | WNOWAIT) || info.si_pid) {
            s.daemon = 0;
            return finish(&s);
        }
        if (aborting) return finish(&s);
        s.phase = RUNNING;
    }
    struct sockaddr_un jobs = {.sun_family = AF_UNIX, .sun_path = SL_JOBS_SOCKET};
    if (s.phase != FAILED && bind_service(s.loop, 2376, control, &s) &&
        bind_service(s.loop, 2377, control, NULL) && bind_service(s.loop, 2380, accept_engine, &jobs) &&
        bind_service(s.loop, 2375, accept_engine, (void *)&engine)) {
        if (event_base_dispatch(s.loop)) s.phase = FAILED;
    } else {
        s.phase = FAILED;
    }
    return finish(&s);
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
    if (argc > 2 && !strcmp(argv[1], "relay")) return relay(argv + 2, 0);
    if (argc == 3 && !strcmp(argv[1], "abort")) return relay(argv + 2, 1);
    return argc == 1 ? gateway() : publish(argv);
}
