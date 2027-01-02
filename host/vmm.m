#import <Virtualization/Virtualization.h>
#import "vmm.h"
#include "../guest/share.h"
#include <sys/socket.h>
#include <unistd.h>

@implementation VZMACAddress { ether_addr_t _address; }
+ (VZMACAddress *)randomLocallyAdministeredAddress {
    VZMACAddress *mac = [self new];
    arc4random_buf(&mac->_address, sizeof(mac->_address));
    mac->_address.octet[0] = (mac->_address.octet[0] & 0xfc) | 2;
    return mac;
}
- (instancetype)initWithString:(NSString *)string {
    uint8_t *o = _address.octet;
    if (!(self = [super init])) return nil;
    o = _address.octet;
    return sscanf(string.UTF8String, "%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", o, o + 1, o + 2, o + 3, o + 4, o + 5) == 6 ? self : nil;
}
- (ether_addr_t)ethernetAddress { return _address; }
- (NSString *)string {
    const uint8_t *o = _address.octet;
    return [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x", o[0], o[1], o[2], o[3], o[4], o[5]];
}
- (BOOL)isLocallyAdministeredAddress { return (_address.octet[0] & 2) != 0; }
- (BOOL)isUnicastAddress { return !(_address.octet[0] & 1); }
- (BOOL)isEqual:(id)other { return [other isKindOfClass:VZMACAddress.class] && [[other string] isEqual:self.string]; }
- (NSUInteger)hash { return self.string.hash; }
- (id)copyWithZone:(NSZone *)__unused zone { return self; }
@end

@implementation VZVirtioSocketConnection { int _fd; }
- (instancetype)initWithDescriptor:(int)fd {
    if ((self = [super init])) _fd = fd;
    return self;
}
- (int)fileDescriptor { @synchronized(self) { return _fd; } }
- (void)close {
    @synchronized(self) {
        if (_fd >= 0) close(_fd);
        _fd = -1;
    }
}
- (void)dealloc { [self close]; }
@end

@implementation VZVirtioSocketListener
@end

@implementation VZVirtioSocketDevice { VZVirtioSocketListener *_listener; }
- (void)connectToPort:(uint32_t)port completionHandler:(void (^)(VZVirtioSocketConnection *, NSError *))handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        int fd = sl_vmm_dial(port);
        if (fd >= 0) setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &(int){1}, sizeof(int));
        VZVirtioSocketConnection *connection = fd < 0 ? nil : [[VZVirtioSocketConnection alloc] initWithDescriptor:fd];
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(connection, connection ? nil : [NSError errorWithDomain:NSPOSIXErrorDomain code:ECONNREFUSED userInfo:nil]);
        });
    });
}
- (void)setSocketListener:(VZVirtioSocketListener *)listener forPort:(uint32_t)__unused port { _listener = listener; }
- (void)arrived:(int)fd {
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &(int){1}, sizeof(int));
    VZVirtioSocketConnection *connection = [[VZVirtioSocketConnection alloc] initWithDescriptor:fd];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_listener.delegate listener:self->_listener shouldAcceptNewConnection:connection fromSocketDevice:self];
    });
}
@end

@implementation VZVirtioNetworkDeviceConfiguration
@end

@implementation VZVirtualMachineConfiguration
- (instancetype)init {
    if ((self = [super init])) _disks = @[];
    return self;
}
@end

static void arrived(void *context, int fd) { [(__bridge VZVirtioSocketDevice *)context arrived:fd]; }
static __weak VZVirtualMachine *running;
static void stopped(void *__unused context, int status) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!status) [running.delegate guestDidStopVirtualMachine:running];
        else [running.delegate virtualMachine:running didStopWithError:[NSError errorWithDomain:@"vmm" code:status userInfo:nil]];
    });
}

@implementation VZVirtualMachine {
    VZVirtualMachineConfiguration *_configuration;
    VZVirtioSocketDevice *_device;
}
- (instancetype)initWithConfiguration:(VZVirtualMachineConfiguration *)configuration {
    if ((self = [super init])) {
        _configuration = configuration;
        _device = [VZVirtioSocketDevice new];
        running = self;
    }
    return self;
}
- (NSArray *)socketDevices { return @[_device]; }
- (void)startWithCompletionHandler:(void (^)(NSError *))handler {
    static const char *const roots[] = {SL_SHARE_ROOTS};
    enum { ROOTS = sizeof(roots) / sizeof(*roots) };
    struct sl_vmm_share shares[ROOTS];
    for (size_t i = 0; i < ROOTS; i++) shares[i] = (struct sl_vmm_share){roots[i] + 1, roots[i]};
    struct sl_vmm_disk disks[2];
    for (NSUInteger i = 0; i < _configuration.disks.count; i++) {
        NSDictionary *disk = _configuration.disks[i];
        disks[i] = (struct sl_vmm_disk){[disk[@"path"] fileSystemRepresentation], [disk[@"writable"] boolValue], [disk[@"full"] boolValue]};
    }
    NSString *folder = [_configuration.disks.lastObject[@"path"] stringByDeletingLastPathComponent];
    struct sl_vmm vmm = {
        .cpus = (uint32_t)_configuration.CPUCount, .memory = _configuration.memorySize,
        .kernel = _configuration.kernel.fileSystemRepresentation, .command_line = _configuration.commandLine.UTF8String,
        .folder = folder.fileSystemRepresentation, .disks = disks, .disk_count = (uint32_t)_configuration.disks.count,
        .shares = shares, .share_count = ROOTS, .console = STDOUT_FILENO,
        .listen_port = 2378, .context = (__bridge void *)_device, .arrived = arrived, .stopped = stopped,
    };
    ether_addr_t mac = _configuration.networkDevices.firstObject.MACAddress.ethernetAddress;
    memcpy(vmm.mac, mac.octet, 6);
    BOOL started = !sl_vmm_start(&vmm);
    dispatch_async(dispatch_get_main_queue(), ^{ handler(started ? nil : [NSError errorWithDomain:@"vmm" code:1 userInfo:nil]); });
}
@end
