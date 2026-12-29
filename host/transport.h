#pragma once
#import <Virtualization/Virtualization.h>

#include <netinet/in.h>

struct sl_route {
    struct in_addr address;
    uint16_t port;
    unsigned index;
    unsigned long long expiry;
};

struct sl_route sl_destination(VZMACAddress *mac, uint32_t port);
void sl_connect(int client, struct sl_route route, dispatch_block_t fallback);
void sl_relay(int client, int guest, dispatch_block_t finished);
void sl_ready(int fd, dispatch_source_type_t type, dispatch_block_t action);
void sl_udp(int fd, int family, VZVirtioSocketConnection *lease);
void sl_forward(int client, VZVirtioSocketConnection *connection, dispatch_block_t finished);
dispatch_source_t sl_listen(int listener, void (^receive)(int));

@interface SLNetwork : NSObject <VZVirtioSocketListenerDelegate>
- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device hostPorts:(NSString *)ports mac:(VZMACAddress *)mac;
@end
