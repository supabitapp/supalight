#import "transport.h"
#import "swap.h"
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

@interface Machine : NSObject <VZVirtualMachineDelegate>
@property(nonatomic) BOOL failed;
@property(nonatomic) BOOL sleeping;
@property(nonatomic) unsigned clients;
@property(nonatomic) uint64_t generation;
@property(nonatomic) uint64_t idle;
@property(nonatomic) int api;
@property(nonatomic) int tasks;
@property(nonatomic) int jobs;
@property(nonatomic) dispatch_source_t manager;
@property(nonatomic) dispatch_source_t runner;
@property(nonatomic) SLNetwork *network;
@property(nonatomic) id swap;
@property(nonatomic) VZVirtioSocketDevice *device;
@property(nonatomic) dispatch_source_t listener;
@property(nonatomic) dispatch_source_t control;
@property(nonatomic) VZVirtioSocketConnection *shutdownChannel;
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

- (void)accept:(int)client port:(uint32_t)port {
    self.clients++;
    self.generation++;
    dispatch_block_t finished = ^{
        self.clients--;
        [self armTimer];
    };
    [self.device connectToPort:port completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (socket && (port == 2375 || port == 2380)) sl_engine(client, socket, finished);
        else if (socket) sl_forward(client, socket, finished);
        else {
            close(client);
            finished();
        }
    }];
}

- (void)listen {
    __weak Machine *weak = self;
    self.listener = sl_listen(self.api, ^(int client) { [weak accept:client port:2375]; });
    self.manager = sl_listen(self.jobs, ^(int client) { [weak accept:client port:2380]; });
    self.runner = sl_listen(self.tasks, ^(int client) { [weak accept:client port:2379]; });
    [self armTimer];
}

- (void)shutdown:(BOOL)sleep {
    self.sleeping = sleep;
    if (!self.listener) return;
    dispatch_source_cancel(self.listener);
    dispatch_source_cancel(self.runner);
    dispatch_source_cancel(self.manager);
    self.manager = nil;
    self.runner = nil;
    self.listener = nil;
    [self.device connectToPort:2376 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (!socket && self.device) {
            fprintf(stderr, "Shutdown: %s\n", error.localizedDescription.UTF8String);
            self.sleeping = NO;
            [self listen];
        }
        self.shutdownChannel = socket;
    }];
}

- (void)checkIdle {
    if (self.clients || !self.listener) return;
    uint64_t generation = self.generation;
    [self.device connectToPort:2377 completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (!socket) {
            [self armTimer];
            return;
        }
        sl_ready(socket.fileDescriptor, DISPATCH_SOURCE_TYPE_READ, ^{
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
    [self.device connectToPort:2375 completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (!self.device) return;
        if (!socket) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ [self waitForRelay:stop]; });
            return;
        }
        [socket close];
        __weak Machine *weak = self;
        self.control = sl_listen(stop, ^(int client) {
            VZVirtioSocketConnection *channel = weak.shutdownChannel;
            [weak shutdown:NO];
            sl_ready(client, DISPATCH_SOURCE_TYPE_READ, ^{
                char request;
                if (channel && read(client, &request, 1) == 1 && request == 'F' &&
                    write(channel.fileDescriptor, &request, 1) != 1) perror("Force shutdown");
                close(client);
            });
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
    if (self.runner) dispatch_source_cancel(self.runner);
    if (self.manager) dispatch_source_cancel(self.manager);
    [self.shutdownChannel close];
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

static VZVirtualMachineConfiguration *configuration(NSString *home, uint64_t cpu, uint64_t mib, bool full, NSString *images, VZSharedDirectory *directory, NSError **error) {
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
    if (directory) {
        VZVirtioFileSystemDeviceConfiguration *share = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"workspace"];
        share.share = [[VZSingleDirectoryShare alloc] initWithDirectory:directory];
        config.directorySharingDevices = [config.directorySharingDevices arrayByAddingObject:share];
        [args appendString:directory.isReadOnly ? @" supalight.share=ro" : @" supalight.share=rw"];
    }
    if (images.length) [args appendFormat:@" supalight.images=%@", images];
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
    return config;
}

static bool isUnixSocket(int fd) {
    struct sockaddr_un address;
    socklen_t size = sizeof(address);
    return getsockname(fd, (struct sockaddr *)&address, &size) == 0 && address.sun_family == AF_UNIX;
}

int main(int argc, const char *argv[]) {
    bool eager = argc == 16 && !strcmp(argv[15], "--eager");
    if (argc != 15 && !eager) return 2;
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        NSString *home = args[1];
        uint64_t cpu = args[2].longLongValue, mib = args[3].longLongValue;
        BOOL full = [args[4] isEqualToString:@"full"];
        uint32_t idle = (uint32_t)args[5].longLongValue;
        NSString *images = args[6], *policy = args[7], *path = args[8];
        BOOL writable = [args[9] isEqualToString:@"rw"];
        uint64_t swap = args[10].longLongValue;
        int sockets[4];
        for (int i = 0; i < 4; i++) {
            int fd = args[i + 11].intValue;
            if (fd < 3 || !isUnixSocket(fd)) {
                fprintf(stderr, "Expected four listening Unix sockets\n");
                return 2;
            }
            for (int j = 0; j < i; j++) if (sockets[j] == fd) return 2;
            sockets[i] = fd;
        }
        int api = sockets[0], stop = sockets[1], tasks = sockets[2], jobs = sockets[3];
        NSError *error = nil;
        VZSharedDirectory *directory = nil;
        if (path.length) {
            NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES].URLByResolvingSymlinksInPath;
            NSURL *state = [NSURL fileURLWithPath:home isDirectory:YES].URLByResolvingSymlinksInPath;
            NSURLRelationship relation;
            if (![NSFileManager.defaultManager getRelationship:&relation ofDirectoryAtURL:url toItemAtURL:state error:&error]
                || relation != NSURLRelationshipOther) {
                fprintf(stderr, "Cannot share a directory containing Supalight's private state\n");
                return 1;
            }
            directory = [[VZSharedDirectory alloc] initWithURL:url readOnly:!writable];
        }
        VZVirtualMachineConfiguration *config = configuration(home, cpu, mib, full, images, directory, &error);
        Machine *delegate = [Machine new];
        if (config && eager) {
            VZLinuxBootLoader *loader = (VZLinuxBootLoader *)config.bootLoader;
            loader.commandLine = [loader.commandLine stringByAppendingString:@" supalight.eager"];
        }
        if (config && swap) {
            delegate.swap = sl_swap(config, swap << 20);
            if (!delegate.swap) {
                fprintf(stderr, "Host-backed swap requires macOS 27 and its SDK\n");
                return 1;
            }
            VZLinuxBootLoader *loader = (VZLinuxBootLoader *)config.bootLoader;
            loader.commandLine = [loader.commandLine stringByAppendingString:@" supalight.swap"];
        }
        if (!config || ![config validateWithError:&error]) {
            fprintf(stderr, "VM configuration: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
        vm.delegate = delegate;
        delegate.api = api;
        delegate.tasks = tasks;
        delegate.jobs = jobs;
        delegate.idle = idle;
        [vm startWithCompletionHandler:^(NSError *failure) {
            if (failure) {
                [delegate virtualMachine:vm didStopWithError:failure];
                return;
            }
            delegate.device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
            delegate.network = [[SLNetwork alloc] initWithDevice:delegate.device hostPorts:policy mac:config.networkDevices.firstObject.MACAddress];
            [delegate waitForRelay:stop];
        }];
        CFRunLoopRun();
        [delegate finish];
        vm.delegate = nil;
        return delegate.failed ? 1 : delegate.sleeping ? 2 : 0;
    }
}
