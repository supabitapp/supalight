#import "transport.h"
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

void sl_ready(int fd, dispatch_source_type_t type, dispatch_block_t action) {
    dispatch_source_t source = dispatch_source_create(type, fd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{ dispatch_source_cancel(source); });
    dispatch_source_set_cancel_handler(source, action);
    dispatch_resume(source);
}

static void finish(int input, int output, dispatch_group_t group, BOOL failed) {
    if (failed) shutdown(input, SHUT_RDWR);
    shutdown(output, failed ? SHUT_RDWR : SHUT_WR);
    dispatch_group_leave(group);
}

static void pump(int input, int output, dispatch_group_t group, NSData *pending, size_t skip) {
    static _Thread_local char buffer[1024 * 1024];
    const char *bytes = pending ? (const char *)pending.bytes + skip : NULL;
    ssize_t count = pending.length - skip;
    for (unsigned round = 0; round < 8; ++round) {
        if (!count) {
            pending = nil;
            bytes = buffer;
            do count = read(input, buffer, sizeof(buffer)); while (count < 0 && errno == EINTR);
            if (count < 0 && errno == EAGAIN) break;
            if (count <= 0) return finish(input, output, group, count < 0);
        }
        while (count) {
            ssize_t sent = write(output, bytes, count);
            if (sent < 0 && errno == EINTR) continue;
            if (sent < 0 && errno == EAGAIN) {
                NSData *rest = pending ?: [NSData dataWithBytes:bytes length:count];
                size_t offset = rest.length - count;
                sl_ready(output, DISPATCH_SOURCE_TYPE_WRITE, ^{ pump(input, output, group, rest, offset); });
                return;
            }
            if (sent <= 0) return finish(input, output, group, YES);
            bytes += sent;
            count -= sent;
        }
    }
    sl_ready(input, DISPATCH_SOURCE_TYPE_READ, ^{ pump(input, output, group, nil, 0); });
}

void sl_forward(int client, VZVirtioSocketConnection *connection, dispatch_block_t finished) {
    sl_relay(client, connection.fileDescriptor, ^{
        [connection close];
        finished();
    });
}

void sl_relay(int client, int guest, dispatch_block_t finished) {
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_group_enter(group);
    fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK);
    fcntl(guest, F_SETFL, fcntl(guest, F_GETFL) | O_NONBLOCK);
    pump(client, guest, group, nil, 0);
    pump(guest, client, group, nil, 0);
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        finished();
        close(client);
    });
}

dispatch_source_t sl_listen(int listener, dispatch_queue_t queue, void (^receive)(int)) {
    fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, queue);
    dispatch_source_set_event_handler(source, ^{
        for (int client; (client = accept(listener, NULL, NULL)) >= 0;) {
            if (client < getdtablesize() / 2) receive(client);
            else close(client);
        }
    });
    dispatch_resume(source);
    return source;
}
