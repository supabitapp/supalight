#include "stream.h"
#include <errno.h>
#include <limits.h>
#include <sys/socket.h>
#include <unistd.h>

static int64_t moved(ssize_t count) {
    if (count >= 0) return count;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return SL_IO_AGAIN;
    if (errno == EINTR) return SL_IO_INTERRUPTED;
    if (errno == ECONNRESET) return SL_IO_RESET;
    return errno == EPIPE ? SL_IO_PIPE : SL_IO_FAILED;
}

int64_t sl_io_read(int32_t fd, uint8_t *data, size_t size) {
    return moved(read(fd, data, size));
}

int64_t sl_io_write(int32_t fd, const uint8_t *data, size_t size) {
    return moved(write(fd, data, size));
}

void sl_io_shut(int32_t fd, uint32_t how) {
#ifdef __APPLE__
    if (how == SL_SHUT_READ) return;
#endif
    shutdown(fd, how == SL_SHUT_READ ? SHUT_RD : SHUT_WR);
}

void sl_io_unbound(int32_t fd) {
#ifdef SO_SNDBUFFORCE
    setsockopt(fd, SOL_SOCKET, SO_SNDBUFFORCE, &(int){INT_MAX}, sizeof(int));
#else
    (void)fd;
#endif
}
