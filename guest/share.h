#pragma once

#define SL_SHARE_ROOTS "/Users", "/Volumes", "/private"

enum { SL_SHARE_PORT = 2381, SL_SHARE_BATCH = 65536, SL_SHARE_CHECK_MS = 1000 };

enum {
    SL_SHARE_CONTENT = 0x01,
    SL_SHARE_ATTRIBUTES = 0x02,
    SL_SHARE_CREATED = 0x04,
    SL_SHARE_BITS = 0x07,
    SL_SHARE_INTENT = 0x40,
};

struct sl_share_state {
    unsigned long long size, modified;
};
