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

static void pump(int input, int output, dispatch_group_t group, NSData *pending) {
    char buffer[65536];
    const char *bytes = pending.bytes;
    ssize_t count = pending.length;
    if (!pending) {
        bytes = buffer;
        do count = read(input, buffer, sizeof(buffer)); while (count < 0 && errno == EINTR);
        if (count < 0 && errno == EAGAIN) {
            sl_ready(input, DISPATCH_SOURCE_TYPE_READ, ^{ pump(input, output, group, nil); });
            return;
        }
    }
    while (count > 0) {
        ssize_t sent = write(output, bytes, count);
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && errno == EAGAIN) {
            NSData *rest = [NSData dataWithBytes:bytes length:count];
            sl_ready(output, DISPATCH_SOURCE_TYPE_WRITE, ^{ pump(input, output, group, rest); });
            return;
        }
        if (sent <= 0) { count = -1; break; }
        bytes += sent;
        count -= sent;
        if (!count) {
            sl_ready(input, DISPATCH_SOURCE_TYPE_READ, ^{ pump(input, output, group, nil); });
            return;
        }
    }
    if (count < 0) shutdown(input, SHUT_RDWR);
    shutdown(output, count < 0 ? SHUT_RDWR : SHUT_WR);
    dispatch_group_leave(group);
}

void sl_forward(int client, VZVirtioSocketConnection *connection, dispatch_block_t finished) {
    int guest = connection.fileDescriptor;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_group_enter(group);
    fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK);
    fcntl(guest, F_SETFL, fcntl(guest, F_GETFL) | O_NONBLOCK);
    pump(client, guest, group, nil);
    pump(guest, client, group, nil);
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        [connection close];
        close(client);
        finished();
    });
}

dispatch_source_t sl_listen(int listener, void (^receive)(int)) {
    fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        int client = accept(listener, NULL, NULL);
        if (client >= 0) receive(client);
    });
    dispatch_resume(source);
    return source;
}
