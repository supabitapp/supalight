#pragma once

#define SL_SHARE_ROOTS "/Users", "/Volumes", "/private"

enum { SL_SHARE_PORT = 2381, SL_SHARE_BATCH = 65536 };

enum {
    SL_SHARE_ATTRIBUTES = 0x01,
    SL_SHARE_CREATED = 0x02,
    SL_SHARE_DELETED = 0x04,
    SL_SHARE_DIRECTORY = 0x08,
    SL_SHARE_MISSED = 0x10,
    SL_SHARE_BITS = 0x1f,
    SL_SHARE_INTENT = 0x40,
    SL_SHARE_UNMOUNTED = 0x80,
};

struct sl_share_state {
    unsigned long long size, modified, changed;
};
