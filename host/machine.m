#import <Virtualization/Virtualization.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int sl_timeout(int fd) {
    struct timeval timeout = {.tv_sec = 5};
    return setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
}

static void whenReady(int fd, dispatch_source_type_t type, dispatch_block_t action) {
    dispatch_source_t source = dispatch_source_create(type, fd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{ dispatch_source_cancel(source); });
    dispatch_source_set_cancel_handler(source, action);
    dispatch_resume(source);
}

static void pump(int input, int output, dispatch_group_t group, NSData *pending) {
    char buffer[65536];
    const char *bytes = pending.bytes;
    ssize_t count = pending.length;
    if (!pending) {
        bytes = buffer;
        do count = read(input, buffer, sizeof(buffer)); while (count < 0 && errno == EINTR);
        if (count < 0 && errno == EAGAIN) {
            whenReady(input, DISPATCH_SOURCE_TYPE_READ, ^{ pump(input, output, group, nil); });
            return;
        }
    }
    while (count > 0) {
        ssize_t sent = write(output, bytes, count);
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && errno == EAGAIN) {
            NSData *rest = [NSData dataWithBytes:bytes length:count];
            whenReady(output, DISPATCH_SOURCE_TYPE_WRITE, ^{ pump(input, output, group, rest); });
            return;
        }
        if (sent <= 0) { count = -1; break; }
        bytes += sent;
        count -= sent;
        if (!count) {
            whenReady(input, DISPATCH_SOURCE_TYPE_READ, ^{ pump(input, output, group, nil); });
            return;
        }
    }
    if (count < 0) shutdown(input, SHUT_RDWR);
    shutdown(output, count < 0 ? SHUT_RDWR : SHUT_WR);
    dispatch_group_leave(group);
}

static void forward(int client, VZVirtioSocketConnection *connection, dispatch_block_t finished) {
    int guest = connection.fileDescriptor;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_group_enter(group);
    fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK);
    fcntl(guest, F_SETFL, fcntl(guest, F_GETFL) | O_NONBLOCK);
    pump(client, guest, group, nil);
    pump(guest, client, group, nil);
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        [connection close];
        close(client);
        finished();
    });
}

static dispatch_source_t listenOn(int listener, void (^receive)(int)) {
    fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        int client = accept(listener, NULL, NULL);
        if (client >= 0) receive(client);
    });
    dispatch_resume(source);
    return source;
}

@interface Machine : NSObject <VZVirtualMachineDelegate>
@property(nonatomic) BOOL failed;
@property(nonatomic) BOOL sleeping;
@property(nonatomic) unsigned clients;
@property(nonatomic) uint64_t generation;
@property(nonatomic) uint64_t idle;
@property(nonatomic) int api;
@property(nonatomic) VZVirtioSocketDevice *device;
@property(nonatomic) dispatch_source_t listener;
@property(nonatomic) dispatch_source_t control;
@property(nonatomic) dispatch_source_t timer;
@end

@implementation Machine
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
    CFRunLoopStop(CFRunLoopGetMain());
}

- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
    fprintf(stderr, "VM stopped: %s\n", error.localizedDescription.UTF8String);
    self.failed = YES;
    CFRunLoopStop(CFRunLoopGetMain());
}

- (void)armTimer {
    if (!self.timer || !self.listener || self.clients) return;
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, self.idle * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
}

- (void)accept:(int)client {
    self.clients++;
    self.generation++;
    dispatch_block_t finished = ^{
        self.clients--;
        [self armTimer];
    };
    [self.device connectToPort:2375 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (socket) forward(client, socket, finished);
        else {
            close(client);
            finished();
        }
    }];
}

- (void)listen {
    __weak Machine *weak = self;
    self.listener = listenOn(self.api, ^(int client) { [weak accept:client]; });
    [self armTimer];
}

- (void)shutdown:(BOOL)sleep {
    self.sleeping = sleep;
    if (self.listener) {
        dispatch_source_cancel(self.listener);
        self.listener = nil;
    }
    [self.device connectToPort:2376 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (!socket && self.device) {
            fprintf(stderr, "Shutdown: %s\n", error.localizedDescription.UTF8String);
            self.sleeping = NO;
            if (!self.listener) [self listen];
        }
        [socket close];
    }];
}

- (void)checkIdle {
    if (self.clients || !self.listener) return;
    uint64_t generation = self.generation;
    [self.device connectToPort:2377 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (!socket) {
            [self armTimer];
            return;
        }
        whenReady(socket.fileDescriptor, DISPATCH_SOURCE_TYPE_READ, ^{
            char reply;
            BOOL idle = read(socket.fileDescriptor, &reply, 1) == 1 && reply == '1';
            [socket close];
            if (!self.listener || self.generation != generation) return;
            if (idle) [self shutdown:YES];
            else [self armTimer];
        });
    }];
}

- (void)waitForRelay:(int)stop {
    if (!self.device) return;
    [self.device connectToPort:2375 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (!self.device) return;
        if (!socket) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ [self waitForRelay:stop]; });
            return;
        }
        [socket close];
        __weak Machine *weak = self;
        self.control = listenOn(stop, ^(int client) {
            close(client);
            [weak shutdown:NO];
        });
        if (self.idle) {
            self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(self.timer, ^{ [weak checkIdle]; });
            dispatch_resume(self.timer);
        }
        [self listen];
    }];
}

- (void)finish {
    if (self.timer) dispatch_source_cancel(self.timer);
    if (self.listener) dispatch_source_cancel(self.listener);
    if (self.control) dispatch_source_cancel(self.control);
    self.device = nil;
}
@end

static VZMACAddress *networkAddress(NSString *home, NSError **error) {
    NSString *path = [home stringByAppendingPathComponent:@"mac-address"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        VZMACAddress *address = [VZMACAddress randomLocallyAdministeredAddress];
        return [address.string writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:error] ? address : nil;
    }
    NSString *value = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:error];
    if (!value) return nil;
    VZMACAddress *address = [[VZMACAddress alloc] initWithString:value];
    if (address.isLocallyAdministeredAddress && address.isUnicastAddress) return address;
    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL
        userInfo:@{NSLocalizedDescriptionKey: [@"Invalid MAC address in " stringByAppendingString:path]}];
    return nil;
}

static VZVirtualMachineConfiguration *configuration(NSString *home, uint64_t cpu, uint64_t mib, bool full, NSError **error) {
    NSURL *guest = [NSBundle.mainBundle.executableURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"guest"];
    VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
    config.CPUCount = cpu;
    config.memorySize = mib * 1024 * 1024;
    VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:[guest URLByAppendingPathComponent:@"Image"]];
    loader.initialRamdiskURL = [guest URLByAppendingPathComponent:@"initrd"];
    NSMutableString *args = [@"console=hvc0 loglevel=4 panic=-1 swiotlb=4096 rcupdate.rcu_expedited=1 "
                               "rcutree.jiffies_till_first_fqs=0 rcutree.jiffies_till_next_fqs=1" mutableCopy];
    if (VZLinuxRosettaDirectoryShare.availability == VZLinuxRosettaAvailabilityInstalled) {
        VZVirtioFileSystemDeviceConfiguration *share = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"rosetta"];
        VZLinuxRosettaDirectoryShare *rosetta = [[VZLinuxRosettaDirectoryShare alloc] initWithError:error];
        if (!rosetta) return nil;
        if (@available(macOS 14.0, *)) {
            rosetta.options = [[VZLinuxRosettaUnixSocketCachingOptions alloc] init];
            [args appendString:@" supalight.cache"];
        }
        share.share = rosetta;
        config.directorySharingDevices = @[share];
        [args appendString:@" supalight.rosetta"];
    }
    loader.commandLine = args;
    config.bootLoader = loader;
    NSURL *root = [guest URLByAppendingPathComponent:@"system.ext4"];
    NSURL *data = [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"data.raw"]];
    VZDiskImageStorageDeviceAttachment *systemDisk = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:root
        readOnly:YES cachingMode:VZDiskImageCachingModeCached
        synchronizationMode:VZDiskImageSynchronizationModeFsync error:error];
    if (!systemDisk) return nil;
    VZDiskImageStorageDeviceAttachment *dataDisk = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:data
        readOnly:NO cachingMode:VZDiskImageCachingModeCached
        synchronizationMode:full ? VZDiskImageSynchronizationModeFull : VZDiskImageSynchronizationModeFsync
        error:error];
    if (!dataDisk) return nil;
    config.storageDevices = @[
        [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:systemDisk],
        [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:dataDisk],
    ];
    VZVirtioNetworkDeviceConfiguration *net = [[VZVirtioNetworkDeviceConfiguration alloc] init];
    VZMACAddress *address = networkAddress(home, error);
    if (!address) return nil;
    net.MACAddress = address;
    net.attachment = [[VZNATNetworkDeviceAttachment alloc] init];
    config.networkDevices = @[net];
    config.socketDevices = @[[[VZVirtioSocketDeviceConfiguration alloc] init]];
    config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];
    VZVirtioConsoleDeviceSerialPortConfiguration *serial = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    serial.attachment = [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil fileHandleForWriting:NSFileHandle.fileHandleWithStandardOutput];
    config.serialPorts = @[serial];
    return [config validateWithError:error] ? config : nil;
}

static bool isUnixSocket(int fd) {
    struct sockaddr_un address;
    socklen_t size = sizeof(address);
    return getsockname(fd, (struct sockaddr *)&address, &size) == 0 && address.sun_family == AF_UNIX;
}

uint8_t sl_run(const uint8_t *path, size_t len, uint64_t cpu, uint64_t mib, bool full, uint32_t idle, int api, int stop) {
    @autoreleasepool {
        NSString *home = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
        if (!home || !isUnixSocket(api) || !isUnixSocket(stop)) {
            fprintf(stderr, "Expected the server's Docker and control sockets\n");
            return 1;
        }
        NSError *error = nil;
        VZVirtualMachineConfiguration *config = configuration(home, cpu, mib, full, &error);
        if (!config) {
            fprintf(stderr, "VM configuration: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        Machine *delegate = [Machine new];
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
        vm.delegate = delegate;
        delegate.api = api;
        delegate.idle = idle;
        [vm startWithCompletionHandler:^(NSError *failure) {
            if (failure) {
                [delegate virtualMachine:vm didStopWithError:failure];
                return;
            }
            delegate.device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
            [delegate waitForRelay:stop];
        }];
        CFRunLoopRun();
        [delegate finish];
        vm.delegate = nil;
        return delegate.failed ? 1 : delegate.sleeping ? 2 : 0;
    }
}
