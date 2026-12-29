#pragma once
#include <stdint.h>

enum { SL_NETWORK = 2378, SL_CONNECT = 1, SL_TCP4, SL_TCP6, SL_UDP4, SL_UDP6 };

struct sl_request {
    uint8_t version;
    uint8_t operation;
    uint16_t port;
    uint32_t service;
};

_Static_assert(sizeof(struct sl_request) == 8, "network request size");
