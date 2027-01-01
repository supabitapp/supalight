#import <Virtualization/Virtualization.h>
#import "vmm.h"
#include "../guest/share.h"
#include <dlfcn.h>
#include <pthread/qos.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>
#include <vmnet/vmnet.h>

static sl_vmm_dial_fn dialGuest;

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
        int fd = dialGuest(port);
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

enum { PACKETS = 64, FRAME = 65562 };

static int startNetwork(void) {
    int ends[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, ends)) return -1;
    for (int i = 0; i < 2; i++) {
        int room = 4 * 1024 * 1024, frame = 2 * FRAME;
        setsockopt(ends[i], SOL_SOCKET, SO_RCVBUF, &room, sizeof(room));
        setsockopt(ends[i], SOL_SOCKET, SO_SNDBUF, &frame, sizeof(frame));
    }
    int wire = ends[0];
    xpc_object_t options = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(options, vmnet_operation_mode_key, VMNET_SHARED_MODE);
    if (@available(macOS 15.4, *)) xpc_dictionary_set_bool(options, vmnet_enable_virtio_header_key, true);
    xpc_dictionary_set_bool(options, vmnet_enable_tso_key, true);
    dispatch_queue_t queue = dispatch_queue_create("supalight.network", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block vmnet_return_t result = VMNET_FAILURE;
    static interface_ref interface;
    interface = vmnet_start_interface(options, queue, ^(vmnet_return_t status, xpc_object_t __unused parameters) {
        result = status;
        dispatch_semaphore_signal(ready);
    });
    if (interface) dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    if (result != VMNET_SUCCESS) {
        fprintf(stderr, "Network: vmnet status %d\n", result);
        return -1;
    }
    vmnet_interface_set_event_callback(interface, VMNET_INTERFACE_PACKETS_AVAILABLE, queue, ^(interface_event_t __unused mask, xpc_object_t __unused event) {
        static char *frames;
        if (!frames) frames = malloc((size_t)PACKETS * FRAME);
        struct iovec parts[PACKETS];
        struct vmpktdesc packets[PACKETS];
        int count;
        do {
            for (int i = 0; i < PACKETS; i++) {
                parts[i] = (struct iovec){frames + (size_t)i * FRAME, FRAME};
                packets[i] = (struct vmpktdesc){.vm_pkt_size = FRAME, .vm_pkt_iov = &parts[i], .vm_pkt_iovcnt = 1};
            }
            count = PACKETS;
            if (vmnet_read(interface, packets, &count) != VMNET_SUCCESS) return;
            for (int i = 0; i < count; i++)
                while (send(wire, parts[i].iov_base, packets[i].vm_pkt_size, 0) < 0 && errno == ENOBUFS) usleep(20);
        } while (count == PACKETS);
    });
    [NSThread detachNewThreadWithBlock:^{
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        char *frame = malloc(FRAME);
        for (ssize_t size; (size = recv(wire, frame, FRAME, 0)) > 0;) {
            struct iovec part = {frame, size};
            struct vmpktdesc packet = {.vm_pkt_size = size, .vm_pkt_iov = &part, .vm_pkt_iovcnt = 1};
            int count = 1;
            vmnet_write(interface, &packet, &count);
        }
    }];
    return ends[1];
}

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
    const char *library = getenv("SUPALIGHT_VMM");
    if (!library) library = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"vmm/default.dylib"].fileSystemRepresentation;
    void *image = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!image) fprintf(stderr, "VMM: %s\n", dlerror());
    sl_vmm_start_fn start = image ? (sl_vmm_start_fn)dlsym(image, "sl_vmm_start") : NULL;
    dialGuest = image ? (sl_vmm_dial_fn)dlsym(image, "sl_vmm_dial") : NULL;
    bool ownsNetwork = image && dlsym(image, "sl_vmm_owns_network");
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
        .shares = shares, .share_count = ROOTS, .network = ownsNetwork ? -1 : startNetwork(), .console = STDOUT_FILENO,
        .listen_port = 2378, .context = (__bridge void *)_device, .arrived = arrived, .stopped = stopped,
    };
    ether_addr_t mac = _configuration.networkDevices.firstObject.MACAddress.ethernetAddress;
    memcpy(vmm.mac, mac.octet, 6);
    BOOL started = start && dialGuest && (ownsNetwork || vmm.network >= 0) && !start(&vmm);
    dispatch_async(dispatch_get_main_queue(), ^{ handler(started ? nil : [NSError errorWithDomain:@"vmm" code:1 userInfo:nil]); });
}
@end
