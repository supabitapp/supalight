#import "transport.h"
#include "network.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <netinet/tcp.h>
#include <netinet/tcp_fsm.h>
#include <poll.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

struct sl_route {
    struct in_addr address;
    unsigned index;
    unsigned long long expiry;
};

static const char leasePath[] = "/var/db/dhcpd_leases";

static unsigned bridge(struct in_addr address) {
    struct ifaddrs *list;
    if (getifaddrs(&list)) return 0;
    unsigned index = 0;
    for (struct ifaddrs *entry = list; entry; entry = entry->ifa_next) {
        if (!entry->ifa_addr || entry->ifa_addr->sa_family != AF_INET || !entry->ifa_netmask ||
            strncmp(entry->ifa_name, "bridge", 6) || !(entry->ifa_flags & IFF_UP)) continue;
        uint32_t local = ((struct sockaddr_in *)entry->ifa_addr)->sin_addr.s_addr;
        uint32_t mask = ((struct sockaddr_in *)entry->ifa_netmask)->sin_addr.s_addr;
        if (address.s_addr != local && (address.s_addr & mask) == (local & mask)) {
            index = if_nametoindex(entry->ifa_name);
            break;
        }
    }
    freeifaddrs(list);
    return index;
}

static struct sl_route lookup(VZMACAddress *mac) {
    NSString *leases = [NSString stringWithContentsOfFile:@(leasePath) encoding:NSUTF8StringEncoding error:nil];
    struct sl_route route = {0};
    NSMutableIndexSet *others = [NSMutableIndexSet indexSet];
    unsigned long long now = time(NULL);
    ether_addr_t expected = mac.ethernetAddress;
    for (NSString *entry in [leases componentsSeparatedByString:@"}"]) {
        uint8_t hardware[6] = {0};
        char ip[INET_ADDRSTRLEN] = {0};
        unsigned long long expiry = 0;
        for (NSString *field in [entry componentsSeparatedByString:@"\n"]) {
            const char *text = field.UTF8String;
            if (sscanf(text, " hw_address=1,%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", &hardware[0], &hardware[1],
                       &hardware[2], &hardware[3], &hardware[4], &hardware[5]) == 6) continue;
            if (sscanf(text, " ip_address=%15[0-9.]", ip) == 1) continue;
            sscanf(text, " lease=%llx", &expiry);
        }
        struct in_addr address;
        if (expiry <= now || inet_pton(AF_INET, ip, &address) != 1) continue;
        if (memcmp(hardware, &expected, 6)) {
            [others addIndex:address.s_addr];
        } else {
            if (route.expiry) return (struct sl_route){0};
            route.address = address;
            route.expiry = expiry;
        }
    }
    if (route.expiry && ![others containsIndex:route.address.s_addr]) route.index = bridge(route.address);
    return route;
}

static struct sl_route destination(VZMACAddress *mac) {
    static struct stat previous;
    static VZMACAddress *owner;
    static struct sl_route route;
    struct stat current;
    if (stat(leasePath, &current)) return (struct sl_route){0};
    if (route.expiry <= (unsigned long long)time(NULL) || ![owner isEqual:mac] ||
        previous.st_ino != current.st_ino || previous.st_size != current.st_size ||
        previous.st_mtimespec.tv_sec != current.st_mtimespec.tv_sec ||
        previous.st_mtimespec.tv_nsec != current.st_mtimespec.tv_nsec) {
        previous = current;
        owner = mac;
        route = lookup(mac);
        if (!route.index) route.expiry = time(NULL) + 1;
    }
    return route;
}

static BOOL ownsNeighbor(struct sl_route route, VZMACAddress *mac) {
    int fd = socket(PF_ROUTE, SOCK_RAW, AF_INET);
    if (fd < 0) return NO;
    struct {
        struct rt_msghdr header;
        struct sockaddr_in address;
    } query = {
        .header = {.rtm_msglen = sizeof(query), .rtm_version = RTM_VERSION, .rtm_type = RTM_GET,
                   .rtm_index = route.index, .rtm_flags = RTF_IFSCOPE, .rtm_addrs = RTA_DST, .rtm_seq = 1},
        .address = {.sin_len = sizeof(struct sockaddr_in), .sin_family = AF_INET, .sin_addr = route.address}
    };
    struct {
        struct rt_msghdr header;
        struct sockaddr_in address;
        struct sockaddr_dl link;
    } reply;
    ssize_t bytes = -1;
    if (write(fd, &query, sizeof(query)) == sizeof(query)) {
        for (unsigned i = 0; i < 8; i++) {
            bytes = recv(fd, &reply, sizeof(reply), MSG_DONTWAIT);
            if (bytes < (ssize_t)sizeof(reply.header) ||
                (reply.header.rtm_pid == getpid() && reply.header.rtm_seq == query.header.rtm_seq)) break;
        }
    }
    close(fd);
    if (bytes < (ssize_t)sizeof(reply) || reply.header.rtm_pid != getpid() || reply.header.rtm_seq != query.header.rtm_seq ||
        reply.header.rtm_type != RTM_GET || reply.header.rtm_errno || reply.header.rtm_index != route.index ||
        !(reply.header.rtm_flags & RTF_LLINFO) || reply.header.rtm_addrs != (RTA_DST | RTA_GATEWAY) ||
        reply.address.sin_family != AF_INET || reply.address.sin_len != sizeof(reply.address) ||
        reply.address.sin_addr.s_addr != route.address.s_addr || reply.link.sdl_family != AF_LINK ||
        reply.link.sdl_index != route.index || reply.link.sdl_alen != 6 || reply.link.sdl_nlen != 0) return NO;
    ether_addr_t expected = mac.ethernetAddress;
    return !memcmp(LLADDR(&reply.link), &expected, 6);
}

static BOOL reserveConnection(void) {
    static uint64_t next;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t interval = NSEC_PER_SEC / 48;
    if (next >= now + 256 * interval) return NO;
    next = MAX(now, next) + interval;
    return YES;
}

BOOL sl_pending(int client, VZVirtioSocketConnection *lease) {
    struct pollfd watch = {.fd = lease.fileDescriptor, .events = POLLIN};
    if (watch.fd < 0 || poll(&watch, 1, 0) != 0) return NO;
    struct tcp_connection_info tcp;
    socklen_t size = sizeof(tcp);
    if (getsockopt(client, IPPROTO_TCP, TCP_CONNECTION_INFO, &tcp, &size)) return NO;
    return tcp.tcpi_state == TCPS_ESTABLISHED || tcp.tcpi_state == TCPS_CLOSE_WAIT;
}

static dispatch_queue_t routing(void) {
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("supalight.routes", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static BOOL finishing(int fd) {
    struct tcp_connection_info tcp;
    socklen_t size = sizeof(tcp);
    if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &tcp, &size)) return NO;
    return tcp.tcpi_state != TCPS_ESTABLISHED && tcp.tcpi_state != TCPS_FIN_WAIT_1 && tcp.tcpi_state != TCPS_FIN_WAIT_2;
}

@implementation SLRoute {
    VZMACAddress *_mac;
    uint32_t _port;
    VZVirtioSocketConnection *_lease;
    NSMutableIndexSet *_relays;
    uint64_t _suspended;
}

- (instancetype)initWithMAC:(VZMACAddress *)mac port:(uint32_t)port lease:(VZVirtioSocketConnection *)lease {
    if ((self = [super init])) {
        _mac = mac;
        _port = port;
        _lease = lease;
        _relays = [NSMutableIndexSet indexSet];
    }
    return self;
}

- (void)connect:(int)client fallback:(dispatch_block_t)fallback {
    if (_port < 1024 || _port > UINT16_MAX || !reserveConnection()) return fallback();
    dispatch_async(routing(), ^{
        [self attempt:client fallback:^{ dispatch_async(dispatch_get_main_queue(), fallback); }];
    });
}

- (void)close {
    [_relays enumerateIndexesUsingBlock:^(NSUInteger fd, BOOL *__unused stop) {
        if (!finishing((int)fd)) shutdown((int)fd, SHUT_RDWR);
    }];
}

- (void)relay:(int)client through:(int)fd {
    if (!sl_pending(client, _lease)) {
        close(fd);
        close(client);
        return;
    }
    [_relays addIndex:fd];
    sl_relay(client, fd, ^{
        [self->_relays removeIndex:fd];
        close(fd);
    });
}

- (void)attempt:(int)client fallback:(dispatch_block_t)fallback {
    if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < _suspended) return fallback();
    struct sl_route route = destination(_mac);
    if (!route.index || !ownsNeighbor(route, _mac)) return fallback();
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(_port), .sin_addr = route.address};
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return fallback();
    int no = 0;
    setsockopt(fd, IPPROTO_TCP, TCP_ENABLE_ECN, &no, sizeof(no));
    int yes = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    if (setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &route.index, sizeof(route.index)) ||
        fcntl(fd, F_SETFL, O_NONBLOCK)) {
        close(fd);
        return fallback();
    }
    __block int result = ECANCELED;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!sl_pending(client, self->_lease)) return;
        result = connect(fd, (const struct sockaddr *)&address, sizeof(address)) ? errno : 0;
    });
    if (result && result != EINPROGRESS) {
        close(fd);
        if (result == ECANCELED) { close(client); return; }
        return fallback();
    }
    dispatch_source_t ready = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0, routing());
    dispatch_source_set_event_handler(ready, ^{ dispatch_source_cancel(ready); });
    dispatch_source_set_cancel_handler(ready, ^{
        int error;
        socklen_t size = sizeof(error);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)) error = errno;
        struct sockaddr_in peer;
        socklen_t length = sizeof(peer);
        BOOL connected = !error && !getpeername(fd, (struct sockaddr *)&peer, &length);
        if (connected) {
            struct sl_route current = destination(self->_mac);
            if (current.index == route.index && current.address.s_addr == route.address.s_addr && ownsNeighbor(route, self->_mac)) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self relay:client through:fd]; });
                return;
            }
        }
        close(fd);
        if (!error && !connected) self->_suspended = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + SL_TCP_SUSPEND_S * NSEC_PER_SEC;
        if (error == ECONNRESET || error == ECONNABORTED) { close(client); return; }
        fallback();
    });
    dispatch_resume(ready);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SL_TCP_WAIT_MS * NSEC_PER_MSEC), routing(), ^{ dispatch_source_cancel(ready); });
}
@end
