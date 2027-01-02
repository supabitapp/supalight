#import "transport.h"
#include "network.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <unistd.h>

static void connectLoopback(uint16_t port, SLConnection *guest) {
    struct sockaddr_in address = {
        .sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    int client = socket(AF_INET, SOCK_STREAM, 0);
    if (client < 0) return;
    fcntl(client, F_SETFL, O_NONBLOCK);
    if (!connect(client, (struct sockaddr *)&address, sizeof(address))) {
        sl_forward(client, guest);
    } else if (errno == EINPROGRESS) {
        sl_ready(client, DISPATCH_SOURCE_TYPE_WRITE, ^{
            int error;
            socklen_t size = sizeof(error);
            if (getsockopt(client, SOL_SOCKET, SO_ERROR, &error, &size) || error) close(client);
            else sl_forward(client, guest);
        });
    } else {
        close(client);
    }
}

static int bindPort(struct sl_request request, int family, int type) {
    int fd = socket(family, type, 0);
    if (fd < 0) return -1;
    int yes = 1;
    if (type == SOCK_STREAM) setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (family == AF_INET6) setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, sizeof(yes));
    struct sockaddr_in v4 = {.sin_family = AF_INET, .sin_port = request.port};
    struct sockaddr_in6 v6 = {.sin6_family = AF_INET6, .sin6_port = request.port};
    memcpy(&v4.sin_addr, request.address, sizeof(v4.sin_addr));
    memcpy(&v6.sin6_addr, request.address, sizeof(v6.sin6_addr));
    int result = family == AF_INET ? bind(fd, (struct sockaddr *)&v4, sizeof(v4))
                                   : bind(fd, (struct sockaddr *)&v6, sizeof(v6));
    if (result || (type == SOCK_STREAM && listen(fd, 256))) {
        int error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

static void publish(struct sl_request request, SLConnection *lease) {
    BOOL udp = request.operation == SL_UDP4 || request.operation == SL_UDP6;
    int family = request.operation == SL_TCP4 || request.operation == SL_UDP4 ? AF_INET : AF_INET6;
    int fd = bindPort(request, family, udp ? SOCK_DGRAM : SOCK_STREAM);
    char reply = fd < 0 ? errno : 0;
    if (write(lease.fileDescriptor, &reply, 1) != 1 || fd < 0) {
        if (fd >= 0) close(fd);
        return;
    }
    if (udp) {
        sl_udp(fd, lease);
        return;
    }
    dispatch_source_t source = sl_listen(fd, dispatch_get_main_queue(), ^(int client) {
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &(int){1}, sizeof(int));
        sl_hand_over(client, ntohl(request.service));
    });
    dispatch_source_set_cancel_handler(source, ^{ close(fd); });
    sl_ready(lease.fileDescriptor, DISPATCH_SOURCE_TYPE_READ, ^{
        dispatch_source_cancel(source);
        [lease close];
    });
}

static void receive(SLConnection *guest, NSIndexSet *allowed, NSMutableData *data) {
    size_t length = sizeof(struct sl_request);
    uint8_t bytes[sizeof(struct sl_request)];
    ssize_t n = read(guest.fileDescriptor, bytes, length - data.length);
    if (n > 0) [data appendBytes:bytes length:n];
    else if (!n || (errno != EAGAIN && errno != EINTR)) return;
    if (data.length != length) {
        sl_ready(guest.fileDescriptor, DISPATCH_SOURCE_TYPE_READ, ^{ receive(guest, allowed, data); });
        return;
    }
    struct sl_request request;
    [data getBytes:&request length:length];
    BOOL tcp = request.operation == SL_TCP4 || request.operation == SL_TCP6;
    if (!request.port) return;
    if (request.operation == SL_CONNECT && [allowed containsIndex:ntohs(request.port)]) {
        connectLoopback(request.port, guest);
    } else if (request.operation == SL_UDP4 || request.operation == SL_UDP6 ||
               (tcp && ntohl(request.service) > 1024)) {
        publish(request, guest);
    }
}

@implementation SLNetwork {
    NSIndexSet *_allowed;
}
- (instancetype)initWithHostPorts:(NSString *)ports {
    if ((self = [super init])) {
        NSMutableIndexSet *allowed = [NSMutableIndexSet indexSet];
        if ([ports isEqualToString:@"all"]) [allowed addIndexesInRange:NSMakeRange(1, UINT16_MAX)];
        else if (![ports isEqualToString:@"none"]) {
            for (NSString *port in [ports componentsSeparatedByString:@","]) [allowed addIndex:port.integerValue];
        }
        _allowed = allowed;
    }
    return self;
}

- (void)arrived:(SLConnection *)guest {
    int fd = guest.fileDescriptor;
    if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)) return;
    receive(guest, _allowed, [NSMutableData data]);
}
@end
