#pragma once
#import <Virtualization/Virtualization.h>

#include <netinet/in.h>

BOOL sl_pending(int client, VZVirtioSocketConnection *lease);
void sl_connect(int client, VZMACAddress *mac, uint32_t port, VZVirtioSocketConnection *lease, dispatch_block_t fallback);
void sl_relay(int client, int guest, dispatch_block_t finished);
void sl_ready(int fd, dispatch_source_type_t type, dispatch_block_t action);
void sl_udp(int fd, int family, VZVirtioSocketConnection *lease);
void sl_engine(int client, VZVirtioSocketConnection *socket, dispatch_block_t finished);
void sl_forward(int client, VZVirtioSocketConnection *connection, dispatch_block_t finished);
dispatch_source_t sl_listen(int listener, void (^receive)(int));
void sl_watch(VZVirtioSocketDevice *device, NSString *path);

@interface SLNetwork : NSObject <VZVirtioSocketListenerDelegate>
- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device hostPorts:(NSString *)ports mac:(VZMACAddress *)mac;
@end
