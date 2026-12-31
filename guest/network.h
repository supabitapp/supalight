#pragma once
#include <stdint.h>

enum { SL_NETWORK = 2378, SL_CONNECT = 1, SL_TCP4, SL_TCP6, SL_UDP4, SL_UDP6 };

enum { SL_VERSION = 4, SL_TCP_READY = 1, SL_TCP_CHECK = 2, SL_TCP_WAIT_MS = 200, SL_TCP_LARGE = 16777216 };

struct sl_request {
    uint8_t version;
    uint8_t operation;
    uint16_t port;
    uint32_t service;
    uint32_t direct;
    uint8_t address[16];
};

_Static_assert(sizeof(struct sl_request) == 28, "network request size");

enum { SL_UDP_QUEUE = 1048576, SL_UDP_TIMEOUT = 90, SL_UDP_PEERS = 512 };

struct sl_datagram {
    uint8_t peer[28];
    uint16_t length;
};

_Static_assert(sizeof(struct sl_datagram) == 30, "datagram header size");

#ifdef __linux__
#include <sys/socket.h>
struct event_base;
struct sockaddr_in;
int sl_routes(struct event_base *loop);
uint16_t sl_route(const struct sockaddr_in *target);
int sl_datagrams(struct event_base *loop, int lease, const struct sockaddr *target, socklen_t size);
#endif
