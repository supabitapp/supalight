#import "transport.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/tcp.h>
#include <time.h>
#include <unistd.h>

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

struct sl_route sl_destination(VZMACAddress *mac, uint32_t port) {
    if (port < 1024 || port > UINT16_MAX) return (struct sl_route){0};
    NSString *leases = [NSString stringWithContentsOfFile:@"/var/db/dhcpd_leases"
                                               encoding:NSUTF8StringEncoding error:nil];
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
        if (expiry <= (unsigned long long)time(NULL) || memcmp(hardware, &expected, 6) ||
            inet_pton(AF_INET, ip, &address) != 1) continue;
        unsigned index = bridge(address);
        if (index) return (struct sl_route){address, htons(port), index, expiry};
    }
    return (struct sl_route){0};
}

static BOOL reserveConnection(void) {
    static uint64_t next;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t interval = NSEC_PER_SEC / 48;
    if (next >= now + 256 * interval) return NO;
    next = MAX(now, next) + interval;
    return YES;
}

void sl_connect(int client, struct sl_route route, dispatch_block_t fallback) {
    if (!route.index || route.expiry <= (unsigned long long)time(NULL) || !reserveConnection())
        return fallback();
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = route.port, .sin_addr = route.address};
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return fallback();
    int yes = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    if (setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &route.index, sizeof(route.index)) ||
        fcntl(fd, F_SETFL, O_NONBLOCK) ||
        (connect(fd, (struct sockaddr *)&address, sizeof(address)) && errno != EINPROGRESS)) {
        close(fd);
        return fallback();
    }
    dispatch_queue_t queue = dispatch_get_main_queue();
    dispatch_source_t ready = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0, queue);
    __block BOOL connected = NO;
    dispatch_source_set_event_handler(ready, ^{
        int error;
        socklen_t size = sizeof(error);
        connected = !getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) && !error;
        dispatch_source_cancel(ready);
    });
    dispatch_source_set_cancel_handler(ready, ^{
        if (connected) sl_relay(client, fd, ^{ close(fd); });
        else {
            close(fd);
            fallback();
        }
    });
    dispatch_resume(ready);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), queue, ^{ dispatch_source_cancel(ready); });
}
