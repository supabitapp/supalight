#import "transport.h"
#import "swap.h"
#include <fcntl.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

enum { SL_PROBES = 8, SL_QUEUE = 128, SL_ANSWER = 8184 };
static const char SL_PING[] = "GET /_ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";

@interface Probe : NSObject
@property(nonatomic) int client;
@property(nonatomic) BOOL done;
@property(nonatomic) uint64_t deadline;
@property(nonatomic, readonly) BOOL timely;
@property(nonatomic) dispatch_source_t listener;
@property(nonatomic) dispatch_source_t timer;
@property(nonatomic) dispatch_source_t reader;
@end

@implementation Probe
- (BOOL)timely {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < self.deadline;
}
@end

static BOOL waiting(int client) {
    char byte;
    ssize_t count;
    do count = recv(client, &byte, 1, MSG_PEEK | MSG_DONTWAIT); while (count < 0 && errno == EINTR);
    return count < 0 && errno == EAGAIN;
}

static NSNumber *socketNode(NSString *path) {
    struct stat node;
    return !lstat(path.fileSystemRepresentation, &node) && S_ISSOCK(node.st_mode) ? @(node.st_ino) : nil;
}

static NSUInteger answerEnd(NSData *reply) {
    NSRange blank = [reply rangeOfData:[NSData dataWithBytes:"\r\n\r\n" length:4] options:0
                                 range:NSMakeRange(0, reply.length)];
    NSUInteger end = blank.location == NSNotFound ? 0 : NSMaxRange(blank) + 2;
    return end <= reply.length ? end : 0;
}

@interface Machine : NSObject <VZVirtualMachineDelegate>
@property(nonatomic) BOOL failed;
@property(nonatomic) BOOL sleeping;
@property(nonatomic) unsigned clients;
@property(nonatomic) uint64_t generation;
@property(nonatomic) uint64_t idle;
@property(nonatomic) int api;
@property(nonatomic) int tasks;
@property(nonatomic) int jobs;
@property(nonatomic) int status;
@property(nonatomic) NSString *home;
@property(nonatomic) NSDictionary<NSString *, NSNumber *> *nodes;
@property(nonatomic) NSMutableSet<Probe *> *probing;
@property(nonatomic) unsigned connecting;
@property(nonatomic) dispatch_source_t prober;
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

- (BOOL)live:(Probe *)probe {
    return !probe.done && probe.listener && self.listener == probe.listener && probe.timely && waiting(probe.client);
}

- (void)turnAway:(int)client {
    if (!self.listener && self.sleeping && waiting(client)) send(client, "sleeping\n", 9, MSG_DONTWAIT);
    close(client);
}

- (BOOL)kept:(NSString *)name {
    NSNumber *node = socketNode([self.home stringByAppendingPathComponent:name]);
    return node && [node isEqual:self.nodes[name]];
}

- (void)reply:(Probe *)probe state:(NSData *)state answer:(NSData *)answer dormant:(BOOL)dormant {
    if (probe.done) return;
    probe.done = YES;
    BOOL ready = answer && waiting(probe.client) && self.listener == probe.listener && [self kept:@"run.sock"] &&
        [self kept:dormant ? @"jobs.sock" : @"docker.sock"];
    if (!probe.timely) {
        close(probe.client);
    } else if (ready) {
        struct iovec parts[] = {{(void *)state.bytes, state.length}, {"\n", 1}, {(void *)answer.bytes, answer.length}};
        struct msghdr message = {.msg_iov = parts, .msg_iovlen = 3};
        sendmsg(probe.client, &message, MSG_DONTWAIT);
        close(probe.client);
    } else {
        [self turnAway:probe.client];
    }
    dispatch_source_cancel(probe.timer);
    if (self.probing.count == SL_PROBES) dispatch_resume(self.prober);
    [self.probing removeObject:probe];
}

- (void)cut:(Probe *)probe {
    if (probe.reader) dispatch_source_cancel(probe.reader);
    else [self reply:probe state:nil answer:nil dormant:NO];
}

- (void)ask:(Probe *)probe port:(uint32_t)port then:(void (^)(NSData *))then {
    if (self.connecting == SL_PROBES || ![self live:probe]) {
        then(nil);
        return;
    }
    self.connecting++;
    [self.device connectToPort:port completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        self.connecting--;
        int ends[2];
        if (!socket || ![self live:probe] || socketpair(AF_UNIX, SOCK_STREAM, 0, ends)) {
            [socket close];
            then(nil);
            return;
        }
        int relay = ends[0], local = ends[1];
        BOOL state = port == 2379;
        NSMutableData *reply = [NSMutableData data];
        __block BOOL complete = NO, relayed = NO;
        __block int halves = 2;
        dispatch_block_t left = ^{
            if (--halves) return;
            probe.reader = nil;
            then(complete ? reply : nil);
        };
        dispatch_source_t reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, local, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(reader, ^{
            char buffer[4096];
            ssize_t count = recv(local, buffer, sizeof(buffer), MSG_DONTWAIT);
            if (count < 0 && (errno == EINTR || errno == EAGAIN)) return;
            if (count > 0) [reply appendBytes:buffer length:count];
            NSUInteger end = state ? 0 : answerEnd(reply);
            complete = count >= 0 && reply.length <= SL_ANSWER && (state ? !count : end && end == reply.length);
            if (count <= 0 || end || reply.length > SL_ANSWER) dispatch_source_cancel(reader);
        });
        dispatch_source_set_cancel_handler(reader, ^{
            close(local);
            if (!relayed) shutdown(socket.fileDescriptor, SHUT_RDWR);
            left();
        });
        probe.reader = reader;
        dispatch_resume(reader);
        dispatch_block_t finished = ^{
            relayed = YES;
            left();
        };
        if (state) sl_forward(relay, socket, finished);
        else sl_engine(relay, socket, finished);
        const char *request = state ? "\0\0\0\0" : SL_PING;
        size_t size = state ? 4 : sizeof(SL_PING) - 1;
        if (send(local, request, size, MSG_DONTWAIT) != (ssize_t)size) dispatch_source_cancel(reader);
    }];
}

- (void)probe:(int)client {
    Probe *probe = [Probe new];
    probe.client = client;
    probe.listener = self.listener;
    probe.deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5 * NSEC_PER_SEC;
    probe.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(probe.timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(probe.timer, ^{ [self cut:probe]; });
    dispatch_resume(probe.timer);
    [self.probing addObject:probe];
    if (self.probing.count == SL_PROBES) dispatch_suspend(self.prober);
    [self ask:probe port:2379 then:^(NSData *state) {
        BOOL dormant = state.length == 7 && !memcmp(state.bytes, "dormant", 7);
        if (!dormant && (state.length != 6 || memcmp(state.bytes, "docker", 6))) {
            [self reply:probe state:nil answer:nil dormant:NO];
            return;
        }
        [self ask:probe port:dormant ? 2380 : 2375 then:^(NSData *answer) {
            [self reply:probe state:state answer:answer dormant:dormant];
        }];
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
    for (Probe *probe in self.probing.copy) [self cut:probe];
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
        NSMutableDictionary<NSString *, NSNumber *> *nodes = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"docker.sock", @"jobs.sock", @"run.sock"]) {
            NSNumber *node = socketNode([self.home stringByAppendingPathComponent:name]);
            if (node) nodes[name] = node;
        }
        self.nodes = nodes;
        self.probing = [NSMutableSet set];
        self.prober = sl_listen(self.status, ^(int client) { [weak probe:client]; });
        [self listen];
    }];
}

- (void)finish {
    if (self.timer) dispatch_source_cancel(self.timer);
    if (self.listener) dispatch_source_cancel(self.listener);
    if (self.control) dispatch_source_cancel(self.control);
    if (self.runner) dispatch_source_cancel(self.runner);
    if (self.manager) dispatch_source_cancel(self.manager);
    for (Probe *probe in self.probing.copy) [self reply:probe state:nil answer:nil dormant:NO];
    if (self.prober) dispatch_source_cancel(self.prober);
    int client;
    for (int left = SL_QUEUE; left && (client = accept(self.status, NULL, NULL)) >= 0; left--) [self turnAway:client];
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
    NSMutableString *args = [@"console=hvc0 loglevel=4 panic=-1 swiotlb=512 rcupdate.rcu_expedited=1 "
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

static int statusSocket(NSString *home, int backlog) {
    const char *path = [home stringByAppendingPathComponent:@"probe.sock"].fileSystemRepresentation;
    const char *staging = [home stringByAppendingPathComponent:@"probe.new"].fileSystemRepresentation;
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    struct stat taken;
    if (strlcpy(address.sun_path, staging, sizeof(address.sun_path)) >= sizeof(address.sun_path)) return -1;
    if (!lstat(path, &taken) && !S_ISSOCK(taken.st_mode)) return -1;
    if (!lstat(staging, &taken) && (!S_ISSOCK(taken.st_mode) || unlink(staging))) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    mode_t mask = umask(0177);
    int bound = fd >= 0 && !bind(fd, (struct sockaddr *)&address, sizeof(address));
    umask(mask);
    if (bound && !fcntl(fd, F_SETFL, O_NONBLOCK) && (!backlog || !listen(fd, backlog)) && !rename(staging, path)) return fd;
    if (bound) unlink(staging);
    if (fd >= 0) close(fd);
    return -1;
}

int sl_worker(void) {
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        bool eager = args.count == 16 && [args[15] isEqualToString:@"--eager"];
        if (args.count != 15 && !eager) return 2;
        signal(SIGPIPE, SIG_IGN);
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
        NSString *endpoint = [home stringByAppendingPathComponent:@"probe.sock"];
        int status = statusSocket(home, SL_QUEUE);
        NSNumber *owned = socketNode(endpoint);
        if (status < 0 || !owned) {
            fprintf(stderr, "Cannot listen at %s\n", endpoint.fileSystemRepresentation);
            return 1;
        }
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
        vm.delegate = delegate;
        delegate.api = api;
        delegate.tasks = tasks;
        delegate.jobs = jobs;
        delegate.status = status;
        delegate.home = home;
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
        int code = delegate.failed ? 1 : delegate.sleeping ? 2 : 0;
        BOOL published = [socketNode(endpoint) isEqual:owned];
        int retired = published && code == 2 ? statusSocket(home, 0) : -1;
        if (retired >= 0) close(retired);
        if (published && code != 2) unlink(endpoint.fileSystemRepresentation);
        [delegate finish];
        vm.delegate = nil;
        return code;
    }
}
