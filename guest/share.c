#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <linux/vm_sockets.h>
#include "share.h"

static int complete(int host, void *data, size_t size) {
    char *next = data;
    while (size) {
        ssize_t count = read(host, next, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        next += count;
        size -= count;
    }
    return 1;
}

static int sent(int host, const void *data, size_t size) {
    const char *next = data;
    while (size) {
        ssize_t count = write(host, next, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        next += count;
        size -= count;
    }
    return 1;
}

static int ask(int host, int device) {
    static char watched[SL_SHARE_BATCH];
    ssize_t size;
    while ((size = read(device, watched, sizeof(watched))) > 0) {
        uint32_t header = htonl(size);
        if (!sent(host, &header, sizeof(header)) || !sent(host, watched, size)) return 0;
    }
    return 1;
}

static int64_t now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec * 1000LL + time.tv_nsec / 1000000;
}

static void serve(int host, int device) {
    static char batch[SL_SHARE_BATCH];
    struct pollfd wire = {.fd = host, .events = POLLIN};
    int64_t next = now();
    for (;;) {
        int64_t wait = next - now();
        if (wait <= 0) {
            if (!ask(host, device)) return;
            next = now() + SL_SHARE_CHECK_MS;
            continue;
        }
        int ready = poll(&wire, 1, wait);
        if (ready < 0 && errno != EINTR) return;
        if (ready <= 0) continue;
        uint32_t header;
        if (!complete(host, &header, sizeof(header))) return;
        size_t size = ntohl(header);
        if (!size || size > sizeof(batch) || !complete(host, batch, size)) return;
        if (write(device, batch, size) != (ssize_t)size) perror("refresh shared paths");
    }
}

int main(void) {
    int device = open("/dev/refresh", O_RDWR | O_CLOEXEC);
    struct sockaddr_vm address = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = SL_SHARE_PORT};
    int listener = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (device < 0 || listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) || listen(listener, 1)) {
        perror("share changes");
        return 1;
    }
    for (;;) {
        struct sockaddr_vm peer;
        socklen_t size = sizeof(peer);
        int host = accept4(listener, (struct sockaddr *)&peer, &size, SOCK_CLOEXEC);
        if (host < 0 && errno == EINTR) continue;
        if (host < 0) {
            perror("share changes");
            return 1;
        }
        if (peer.svm_cid == VMADDR_CID_HOST) serve(host, device);
        close(host);
    }
}
