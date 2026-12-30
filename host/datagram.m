#import "transport.h"
#include "../guest/network.h"
#include <arpa/inet.h>
#include <unistd.h>

static uint32_t now(void) {
    return (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_SEC) + 1;
}

static void remember(NSMutableDictionary<NSData *, NSNumber *> *peers, NSData *peer) {
    if (!peers[peer] && peers.count >= SL_UDP_PEERS)
        [peers removeObjectForKey:[peers keysSortedByValueUsingSelector:@selector(compare:)].firstObject];
    peers[peer] = @(now());
}

static void deliver(int fd, NSMutableData *input, NSMutableDictionary<NSData *, NSNumber *> *peers) {
    const uint8_t *bytes = input.bytes;
    NSUInteger position = 0;
    while (input.length - position >= sizeof(struct sl_datagram)) {
        struct sl_datagram header;
        memcpy(&header, bytes + position, sizeof(header));
        size_t length = ntohs(header.length);
        if (input.length - position < sizeof(header) + length) break;
        position += sizeof(header);
        NSData *peer = [NSData dataWithBytes:header.peer length:sizeof(header.peer)];
        NSNumber *last = peers[peer];
        if (last && now() - last.unsignedIntValue < SL_UDP_TIMEOUT) {
            remember(peers, peer);
            sendto(fd, bytes + position, length, MSG_DONTWAIT, (struct sockaddr *)header.peer, header.peer[0]);
        }
        position += length;
    }
    if (position) [input replaceBytesInRange:NSMakeRange(0, position) withBytes:NULL length:0];
}

void sl_udp(int fd, VZVirtioSocketConnection *lease) {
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
    NSMutableDictionary<NSData *, NSNumber *> *peers = [NSMutableDictionary dictionary];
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
            deliver(fd, input, peers);
        }
        if (done || error) {
            dispatch_source_cancel(source);
            dispatch_io_close(channel, DISPATCH_IO_STOP);
        }
    });
    __block size_t pending = 0;
    dispatch_source_set_event_handler(source, ^{
        for (int i = 0; i < 32; ++i) {
            struct { struct sl_datagram header; uint8_t data[UINT16_MAX]; } packet = {0};
            socklen_t length = sizeof(packet.header.peer);
            ssize_t size = recvfrom(fd, packet.data, sizeof(packet.data), MSG_DONTWAIT,
                                    (struct sockaddr *)packet.header.peer, &length);
            if (size < 0) break;
            if (pending >= SL_UDP_QUEUE) continue;
            remember(peers, [NSData dataWithBytes:packet.header.peer length:sizeof(packet.header.peer)]);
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
