#define _GNU_SOURCE
#include <arpa/inet.h>
#include <event2/buffer.h>
#include <event2/bufferevent.h>
#include <event2/event.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "network.h"

struct peer {
    struct peer *next;
    struct event *reply;
    uint64_t activity;
    struct sockaddr_storage source;
    socklen_t size;
};

static struct {
    struct event_base *loop;
    struct bufferevent *channel;
    const struct sockaddr *target;
    socklen_t size;
    struct peer *peers;
    uint64_t sequence;
} server;

static const struct timeval lifetime = {.tv_sec = SL_UDP_TIMEOUT};

static void discard(struct peer *peer) {
    struct peer **link = &server.peers;
    while (*link != peer) link = &(*link)->next;
    *link = peer->next;
    int fd = event_get_fd(peer->reply);
    event_free(peer->reply);
    close(fd);
    free(peer);
}

static void reply(int fd, short flags, void *context) {
    struct peer *peer = context;
    if (flags & EV_TIMEOUT) return discard(peer);
    unsigned char data[UINT16_MAX];
    ssize_t size = recv(fd, data, sizeof(data), 0);
    if (size < 0) return;
    peer->activity = ++server.sequence;
    if (peer->size) {
        sendto(4, data, size, 0, (struct sockaddr *)&peer->source, peer->size);
        return;
    }
    struct evbuffer *output = bufferevent_get_output(server.channel);
    if (evbuffer_get_length(output) >= SL_UDP_QUEUE) return;
    struct sl_datagram header = {.length = htons(size)};
    memcpy(header.peer, &peer->source, sizeof(header.peer));
    if (evbuffer_add(output, &header, sizeof(header)) || evbuffer_add(output, data, size)) _exit(1);
}

static struct peer *lookup(const struct sockaddr_storage *source, socklen_t size) {
    unsigned count = 0;
    struct peer *oldest = server.peers;
    for (struct peer *peer = server.peers; peer; peer = peer->next) {
        if (peer->size == size && !memcmp(&peer->source, source, sizeof(*source))) return peer;
        if (peer->activity < oldest->activity) oldest = peer;
        ++count;
    }
    if (count >= SL_UDP_PEERS) discard(oldest);
    int fd = socket(server.target->sa_family, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    if (fd < 0) return NULL;
    struct peer *peer = calloc(1, sizeof(*peer));
    if (!peer || connect(fd, server.target, server.size) ||
        !(peer->reply = event_new(server.loop, fd, EV_READ | EV_PERSIST, reply, peer))) {
        close(fd);
        free(peer);
        return NULL;
    }
    peer->next = server.peers;
    server.peers = peer;
    peer->source = *source;
    peer->size = size;
    return peer;
}

static void forward(struct sockaddr_storage *source, socklen_t size, const void *data, size_t length) {
    struct peer *peer = lookup(source, size);
    if (!peer) return;
    peer->activity = ++server.sequence;
    if (event_add(peer->reply, &lifetime)) return discard(peer);
    send(event_get_fd(peer->reply), data, length, 0);
}

static void from_guest(int fd, short flags, void *context) {
    (void)flags;
    (void)context;
    struct sockaddr_storage source = {0};
    socklen_t size = sizeof(source);
    unsigned char data[UINT16_MAX];
    ssize_t bytes = recvfrom(fd, data, sizeof(data), 0, (struct sockaddr *)&source, &size);
    if (bytes >= 0) forward(&source, size, data, bytes);
}

static void from_host(struct bufferevent *io, void *context) {
    (void)context;
    struct evbuffer *input = bufferevent_get_input(io);
    struct sl_datagram header;
    while (evbuffer_copyout(input, &header, sizeof(header)) == sizeof(header)) {
        size_t length = ntohs(header.length);
        if (evbuffer_get_length(input) < sizeof(header) + length) return;
        evbuffer_drain(input, sizeof(header));
        struct sockaddr_storage source = {0};
        memcpy(&source, header.peer, sizeof(header.peer));
        unsigned char data[UINT16_MAX];
        if (evbuffer_remove(input, data, length) != (int)length) _exit(1);
        forward(&source, 0, data, length);
    }
}

static void disconnected(struct bufferevent *io, short flags, void *context) {
    (void)io;
    (void)flags;
    (void)context;
    event_base_loopbreak(server.loop);
}

int sl_datagrams(struct event_base *loop, int lease, const struct sockaddr *target, socklen_t size) {
    server.loop = loop;
    server.target = target;
    server.size = size;
    if (evutil_make_socket_nonblocking(4) || evutil_make_socket_nonblocking(lease)) return -1;
    struct event *local = event_new(loop, 4, EV_READ | EV_PERSIST, from_guest, NULL);
    server.channel = bufferevent_socket_new(loop, lease, BEV_OPT_CLOSE_ON_FREE);
    if (!server.channel || !local || event_add(local, NULL)) return -1;
    bufferevent_setcb(server.channel, from_host, NULL, disconnected, NULL);
    bufferevent_setwatermark(server.channel, EV_READ, sizeof(struct sl_datagram), SL_UDP_QUEUE);
    return bufferevent_enable(server.channel, EV_READ | EV_WRITE);
}
