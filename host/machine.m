#import <Virtualization/Virtualization.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

int sl_timeout(int fd) {
    struct timeval timeout = {.tv_sec = 1};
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

static void forward(int client, VZVirtioSocketConnection *connection) {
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
@end

static VZVirtualMachineConfiguration *configuration(NSString *home, uint64_t cpu, uint64_t mib, bool full, NSError **error) {
    NSURL *guest = [NSBundle.mainBundle.executableURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"guest"];
    VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
    config.CPUCount = cpu;
    config.memorySize = mib * 1024 * 1024;
    VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:[guest URLByAppendingPathComponent:@"Image"]];
    loader.initialRamdiskURL = [guest URLByAppendingPathComponent:@"initrd"];
    NSMutableString *args = [@"console=hvc0 loglevel=4 panic=-1 swiotlb=4096 rcupdate.rcu_expedited=1" mutableCopy];
    if (VZLinuxRosettaDirectoryShare.availability == VZLinuxRosettaAvailabilityInstalled) {
        VZVirtioFileSystemDeviceConfiguration *share = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"rosetta"];
        share.share = [[VZLinuxRosettaDirectoryShare alloc] initWithError:error];
        if (!share.share) return nil;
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
    net.attachment = [[VZNATNetworkDeviceAttachment alloc] init];
    config.networkDevices = @[net];
    config.socketDevices = @[[[VZVirtioSocketDeviceConfiguration alloc] init]];
    config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];
    VZVirtioConsoleDeviceSerialPortConfiguration *serial = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    serial.attachment = [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil fileHandleForWriting:NSFileHandle.fileHandleWithStandardOutput];
    config.serialPorts = @[serial];
    return [config validateWithError:error] ? config : nil;
}

int sl_run(const uint8_t *path, size_t len, uint64_t cpu, uint64_t mib, bool full, int api, int stop) {
    @autoreleasepool {
        NSString *home = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
        NSError *error = nil;
        VZVirtualMachineConfiguration *config = configuration(home, cpu, mib, full, &error);
        if (!config) {
            fprintf(stderr, "VM configuration: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        Machine *delegate = [Machine new];
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
        vm.delegate = delegate;
        __block dispatch_source_t docker;
        __block dispatch_source_t control;
        [vm startWithCompletionHandler:^(NSError *failure) {
            if (failure) {
                [delegate virtualMachine:vm didStopWithError:failure];
                return;
            }
            VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
            docker = listenOn(api, ^(int client) {
                [device connectToPort:2375 completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused err) {
                    if (socket) forward(client, socket);
                    else close(client);
                }];
            });
            control = listenOn(stop, ^(int client) {
                close(client);
                [device connectToPort:2376 completionHandler:^(VZVirtioSocketConnection *socket, NSError *err) {
                    if (!socket) fprintf(stderr, "Shutdown: %s\n", err.localizedDescription.UTF8String);
                    [socket close];
                }];
            });
        }];
        CFRunLoopRun();
        if (docker) dispatch_source_cancel(docker);
        if (control) dispatch_source_cancel(control);
        vm.delegate = nil;
        return delegate.failed;
    }
}
