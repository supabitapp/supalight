#pragma once
#import <Foundation/Foundation.h>
#include <net/ethernet.h>

@interface VZMACAddress : NSObject
@property(class, readonly) VZMACAddress *randomLocallyAdministeredAddress;
@property(readonly) ether_addr_t ethernetAddress;
@property(readonly) NSString *string;
@property(readonly) BOOL isLocallyAdministeredAddress;
@property(readonly) BOOL isUnicastAddress;
- (instancetype)initWithString:(NSString *)string;
@end

@interface VZVirtioSocketConnection : NSObject
@property(readonly) int fileDescriptor;
- (void)close;
@end

@class VZVirtioSocketDevice, VZVirtioSocketListener, VZVirtualMachine;

@protocol VZVirtioSocketListenerDelegate <NSObject>
- (BOOL)listener:(VZVirtioSocketListener *)listener shouldAcceptNewConnection:(VZVirtioSocketConnection *)connection
    fromSocketDevice:(VZVirtioSocketDevice *)device;
@end

@interface VZVirtioSocketListener : NSObject
@property(weak) id<VZVirtioSocketListenerDelegate> delegate;
@end

@interface VZVirtioSocketDevice : NSObject
- (void)connectToPort:(uint32_t)port completionHandler:(void (^)(VZVirtioSocketConnection *connection, NSError *error))handler;
- (void)setSocketListener:(VZVirtioSocketListener *)listener forPort:(uint32_t)port;
@end

@interface VZVirtioNetworkDeviceConfiguration : NSObject
@property(copy) VZMACAddress *MACAddress;
@end

@interface VZVirtualMachineConfiguration : NSObject
@property uint64_t CPUCount;
@property uint64_t memorySize;
@property(copy) NSString *kernel;
@property(copy) NSString *commandLine;
@property(copy) NSArray<NSDictionary *> *disks;
@property(copy) NSArray<VZVirtioNetworkDeviceConfiguration *> *networkDevices;
@end

@protocol VZVirtualMachineDelegate <NSObject>
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm;
- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error;
@end

@interface VZVirtualMachine : NSObject
@property(weak) id<VZVirtualMachineDelegate> delegate;
@property(readonly) NSArray<VZVirtioSocketDevice *> *socketDevices;
- (instancetype)initWithConfiguration:(VZVirtualMachineConfiguration *)configuration;
- (void)startWithCompletionHandler:(void (^)(NSError *error))handler;
@end
