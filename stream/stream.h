#pragma once
#include "stream_abi.h"

enum { SL_WIRE_READ, SL_WIRE_WRITE, SL_LOCAL_READ, SL_LOCAL_WRITE, SL_EVENTS, SL_LOCAL_END = SL_EVENTS };
enum { SL_IO_AGAIN = -1, SL_IO_INTERRUPTED = -2, SL_IO_RESET = -3, SL_IO_PIPE = -4, SL_IO_FAILED = -5 };
enum { SL_SHUT_READ, SL_SHUT_WRITE };

int64_t sl_io_read(int32_t fd, uint8_t *data, size_t size);
int64_t sl_io_write(int32_t fd, const uint8_t *data, size_t size);
void sl_io_shut(int32_t fd, uint32_t how);
void sl_io_unbound(int32_t fd);
