#pragma once
#import <Foundation/Foundation.h>
#include <netinet/in.h>

@interface SLConnection : NSObject
@property(readonly) int fileDescriptor;
- (instancetype)initWithDescriptor:(int)fd;
- (void)close;
@end

extern int sl_dialer;
void sl_dial(uint32_t port, void (^handler)(SLConnection *connection));
void sl_relay(int client, int guest, dispatch_block_t finished);
void sl_ready(int fd, dispatch_source_type_t type, dispatch_block_t action);
void sl_udp(int fd, SLConnection *lease);
void sl_engine(int client, SLConnection *socket, dispatch_block_t finished);
void sl_forward(int client, SLConnection *connection);
dispatch_source_t sl_listen(int listener, dispatch_queue_t queue, void (^receive)(int));
void sl_watch(void);

@interface SLNetwork : NSObject
- (instancetype)initWithHostPorts:(NSString *)ports;
- (void)arrived:(SLConnection *)guest;
@end
