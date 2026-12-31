#pragma once
#import <Virtualization/Virtualization.h>

#include <netinet/in.h>

BOOL sl_pending(int client, VZVirtioSocketConnection *lease);
void sl_relay(int client, int guest, dispatch_block_t finished);
void sl_ready(int fd, dispatch_source_type_t type, dispatch_block_t action);
void sl_udp(int fd, VZVirtioSocketConnection *lease);
void sl_engine(int client, VZVirtioSocketConnection *socket, dispatch_block_t finished);
void sl_forward(int client, VZVirtioSocketConnection *connection);
dispatch_source_t sl_listen(int listener, dispatch_queue_t queue, void (^receive)(int));
void sl_watch(VZVirtioSocketDevice *device);

@interface SLRoute : NSObject
- (instancetype)initWithMAC:(VZMACAddress *)mac port:(uint32_t)port lease:(VZVirtioSocketConnection *)lease;
- (void)connect:(int)client fallback:(dispatch_block_t)fallback;
- (void)close;
@end

@interface SLNetwork : NSObject <VZVirtioSocketListenerDelegate>
- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device hostPorts:(NSString *)ports mac:(VZMACAddress *)mac;
@end
