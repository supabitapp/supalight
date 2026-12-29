#define _GNU_SOURCE
#include <arpa/inet.h>
#include <event2/event.h>
#include <event2/listener.h>
#include <nftables/libnftables.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/un.h>
#include <unistd.h>
#include "network.h"

static struct nft_ctx *rules;
static const struct sockaddr_un control = {.sun_family = AF_UNIX, .sun_path = "/run/tcp-routes"};

struct route {
    struct event *watch;
    int reservation;
    uint16_t port;
};

static void release(int fd, short flags, void *context) {
    (void)flags;
    struct route *route = context;
    if (route->port) {
        char command[128];
        snprintf(command, sizeof(command), "delete element ip supalight ports { %u }", route->port);
        if (nft_run_cmd_from_buffer(rules, command)) fprintf(stderr, "Could not remove route for %u\n", route->port);
    }
    if (route->reservation >= 0) close(route->reservation);
    if (route->watch) event_free(route->watch);
    close(fd);
    free(route);
}

static void install(int fd, short flags, void *context) {
    struct route *route = context;
    struct sockaddr_in target;
    if (flags & EV_TIMEOUT || recv(fd, &target, sizeof(target), 0) != sizeof(target) ||
        target.sin_family != AF_INET || !target.sin_port)
        return release(fd, flags, route);
    struct sockaddr_in local = {.sin_family = AF_INET};
    socklen_t size = sizeof(local);
    route->reservation = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (route->reservation < 0 || bind(route->reservation, (struct sockaddr *)&local, size) ||
        getsockname(route->reservation, (struct sockaddr *)&local, &size))
        return release(fd, flags, route);
    char command[160], ip[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &target.sin_addr, ip, sizeof(ip))) return release(fd, flags, route);
    snprintf(command, sizeof(command), "add element ip supalight ports { %u : %s . %u }",
             ntohs(local.sin_port), ip, ntohs(target.sin_port));
    if (nft_run_cmd_from_buffer(rules, command)) return release(fd, flags, route);
    route->port = ntohs(local.sin_port);
    struct event_base *loop = event_get_base(route->watch);
    event_free(route->watch);
    route->watch = event_new(loop, fd, EV_READ, release, route);
    if (!route->watch || event_add(route->watch, NULL) ||
        send(fd, &local.sin_port, sizeof(local.sin_port), MSG_NOSIGNAL) != sizeof(local.sin_port))
        release(fd, flags, route);
}

static void accept_route(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    (void)listener;
    (void)addr;
    (void)size;
    struct route *route = calloc(1, sizeof(*route));
    if (!route) { close(fd); return; }
    route->reservation = -1;
    route->watch = event_new(ctx, fd, EV_READ, install, route);
    if (!route->watch || event_add(route->watch, &(struct timeval){.tv_sec = 2})) release(fd, 0, route);
}

int sl_routes(struct event_base *loop) {
    rules = nft_ctx_new(NFT_CTX_DEFAULT);
    if (!rules) return -1;
    int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0 || bind(fd, (const struct sockaddr *)&control, sizeof(control)) ||
        !evconnlistener_new(loop, accept_route, loop, LEV_OPT_CLOSE_ON_EXEC, 128, fd)) return -1;
    return 0;
}

uint16_t sl_route(const struct sockaddr_in *target) {
    int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    struct timeval limit = {.tv_sec = 1};
    uint16_t port;
    if (fd < 0) return 0;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit)) ||
        connect(fd, (const struct sockaddr *)&control, sizeof(control)) ||
        send(fd, target, sizeof(*target), MSG_NOSIGNAL) != sizeof(*target) ||
        recv(fd, &port, sizeof(port), 0) != sizeof(port)) {
        close(fd);
        return 0;
    }
    return ntohs(port);
}
