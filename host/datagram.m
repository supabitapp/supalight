#import "transport.h"
#include "../guest/network.h"
#include <arpa/inet.h>
#include <unistd.h>

static uint32_t now(void) {
    return (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_SEC) + 1;
}

static void deliver(int fd, int family, NSMutableData *input, uint32_t *seen) {
    const uint8_t *bytes = input.bytes;
    NSUInteger position = 0;
    while (input.length - position >= sizeof(struct sl_datagram)) {
        struct sl_datagram header;
        memcpy(&header, bytes + position, sizeof(header));
        size_t length = ntohs(header.length);
        if (input.length - position < sizeof(header) + length) break;
        position += sizeof(header);
        uint32_t last = seen[ntohs(header.port)];
        if (last && now() - last < SL_UDP_TIMEOUT) {
            seen[ntohs(header.port)] = now();
            struct sockaddr_in v4 = {.sin_family = AF_INET, .sin_port = header.port,
                                     .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
            struct sockaddr_in6 v6 = {.sin6_family = AF_INET6, .sin6_port = header.port,
                                       .sin6_addr = IN6ADDR_LOOPBACK_INIT};
            if (family == AF_INET) sendto(fd, bytes + position, length, MSG_DONTWAIT, (struct sockaddr *)&v4, sizeof(v4));
            else sendto(fd, bytes + position, length, MSG_DONTWAIT, (struct sockaddr *)&v6, sizeof(v6));
        }
        position += length;
    }
    if (position) [input replaceBytesInRange:NSMakeRange(0, position) withBytes:NULL length:0];
}

void sl_udp(int fd, int family, VZVirtioSocketConnection *lease) {
    int capacity = SL_UDP_QUEUE;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &capacity, sizeof(capacity));
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &capacity, sizeof(capacity));
    dispatch_queue_t queue = dispatch_get_main_queue();
    dispatch_io_t channel = dispatch_io_create(DISPATCH_IO_STREAM, lease.fileDescriptor, queue, ^(int error) {
        (void)error;
        [lease close];
    });
    dispatch_io_set_low_water(channel, 1);
    dispatch_io_set_high_water(channel, 65536);
    NSMutableData *clients = [NSMutableData dataWithLength:(UINT16_MAX + 1) * sizeof(uint32_t)];
    NSMutableData *input = [NSMutableData data];
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, queue);
    dispatch_source_set_cancel_handler(source, ^{ close(fd); });
    dispatch_io_read(channel, 0, SIZE_MAX, queue, ^(bool done, dispatch_data_t data, int error) {
        if (data) {
            dispatch_data_apply(data, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                (void)region;
                (void)offset;
                [input appendBytes:buffer length:size];
                return true;
            });
            deliver(fd, family, input, clients.mutableBytes);
        }
        if (done || error) {
            dispatch_source_cancel(source);
            dispatch_io_close(channel, DISPATCH_IO_STOP);
        }
    });
    __block size_t pending = 0;
    dispatch_source_set_event_handler(source, ^{
        for (int i = 0; i < 32; ++i) {
            struct { struct sl_datagram header; uint8_t data[UINT16_MAX]; } packet;
            struct sockaddr_storage addr;
            socklen_t length = sizeof(addr);
            ssize_t size = recvfrom(fd, packet.data, sizeof(packet.data), MSG_DONTWAIT, (struct sockaddr *)&addr, &length);
            if (size < 0) break;
            if (pending >= SL_UDP_QUEUE) continue;
            if (addr.ss_family == AF_INET) {
                struct sockaddr_in *v4 = (void *)&addr;
                if (v4->sin_addr.s_addr != htonl(INADDR_LOOPBACK)) continue;
                packet.header.port = v4->sin_port;
            } else {
                struct sockaddr_in6 *v6 = (void *)&addr;
                if (!IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr)) continue;
                packet.header.port = v6->sin6_port;
            }
            ((uint32_t *)clients.mutableBytes)[ntohs(packet.header.port)] = now();
            packet.header.length = htons(size);
            size_t count = sizeof(packet.header) + size;
            dispatch_data_t data = dispatch_data_create(&packet, count, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            pending += count;
            dispatch_io_write(channel, 0, data, queue, ^(bool done, dispatch_data_t remaining, int error) {
                (void)remaining;
                (void)error;
                if (done) pending -= count;
            });
        }
    });
    dispatch_resume(source);
}
