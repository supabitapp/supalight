#import "transport.h"
#import "native.h"
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

@class Machine;
struct sl_life;
void sl_relay_ready(struct sl_life *life, Machine *machine);
void sl_shutdown_refused(struct sl_life *life, Machine *machine);
void sl_client_arrived(struct sl_life *life);
void sl_client_left(struct sl_life *life, Machine *machine);
void sl_idle_elapsed(const struct sl_life *life, Machine *machine);
void sl_idle_unanswered(const struct sl_life *life, Machine *machine);
void sl_idle_answered(struct sl_life *life, Machine *machine, uint64_t generation, bool idle);
void sl_stop_requested(struct sl_life *life, Machine *machine);
void sl_vm_failed(struct sl_life *life);
bool sl_sleeping(const struct sl_life *life);
bool sl_wakeable(const struct sl_life *life);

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
@property(nonatomic) struct sl_life *life;
@property(nonatomic) int api;
@property(nonatomic) int tasks;
@property(nonatomic) int status;
@property(nonatomic) NSString *home;
@property(nonatomic) NSDictionary<NSString *, NSNumber *> *nodes;
@property(nonatomic) NSMutableSet<Probe *> *probing;
@property(nonatomic) unsigned connecting;
@property(nonatomic) dispatch_source_t prober;
@property(nonatomic) dispatch_source_t runner;
@property(nonatomic) SLNetwork *network;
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
    sl_vm_failed(self.life);
    CFRunLoopStop(CFRunLoopGetMain());
}

- (void)arm:(uint32_t)seconds {
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
}

- (void)accept:(int)client port:(uint32_t)port {
    sl_client_arrived(self.life);
    dispatch_block_t finished = ^{ sl_client_left(self.life, self); };
    [self.device connectToPort:port completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (socket && port == 2375) sl_engine(client, socket, finished);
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
    if (sl_sleeping(self.life) && waiting(client)) send(client, "sleeping\n", 9, MSG_DONTWAIT);
    close(client);
}

- (BOOL)kept:(NSString *)name {
    NSNumber *node = socketNode([self.home stringByAppendingPathComponent:name]);
    return node && [node isEqual:self.nodes[name]];
}

- (void)reply:(Probe *)probe state:(NSData *)state answer:(NSData *)answer {
    if (probe.done) return;
    probe.done = YES;
    BOOL ready = state && waiting(probe.client) && self.listener == probe.listener && [self kept:@"run.sock"] &&
        [self kept:@"docker.sock"];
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
    else [self reply:probe state:nil answer:nil];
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
        if (state.length == 7 && !memcmp(state.bytes, "dormant", 7)) {
            [self reply:probe state:state answer:nil];
        } else if (state.length == 6 && !memcmp(state.bytes, "docker", 6)) {
            [self ask:probe port:2375 then:^(NSData *answer) {
                [self reply:probe state:answer ? state : nil answer:answer];
            }];
        } else {
            [self reply:probe state:nil answer:nil];
        }
    }];
}

- (void)listen {
    __weak Machine *weak = self;
    self.listener = sl_listen(self.api, ^(int client) { [weak accept:client port:2375]; });
    self.runner = sl_listen(self.tasks, ^(int client) { [weak accept:client port:2379]; });
}

- (void)part {
    dispatch_source_cancel(self.listener);
    dispatch_source_cancel(self.runner);
    self.runner = nil;
    self.listener = nil;
    for (Probe *probe in self.probing.copy) [self cut:probe];
    [self.device connectToPort:2376 completionHandler:^(VZVirtioSocketConnection *socket, NSError *error) {
        if (!socket && self.device) {
            fprintf(stderr, "Shutdown: %s\n", error.localizedDescription.UTF8String);
            sl_shutdown_refused(self.life, self);
        }
        self.shutdownChannel = socket;
    }];
}

- (void)askIdle:(uint64_t)generation {
    [self.device connectToPort:2377 completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (!socket) {
            sl_idle_unanswered(self.life, self);
            return;
        }
        sl_ready(socket.fileDescriptor, DISPATCH_SOURCE_TYPE_READ, ^{
            char reply;
            BOOL idle = read(socket.fileDescriptor, &reply, 1) == 1 && reply == '1';
            [socket close];
            sl_idle_answered(self.life, self, generation, idle);
        });
    }];
}

- (void)idleElapsed {
    sl_idle_elapsed(self.life, self);
}

- (void)stopRequested {
    sl_stop_requested(self.life, self);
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
            [weak stopRequested];
            sl_ready(client, DISPATCH_SOURCE_TYPE_READ, ^{
                char request;
                if (channel && read(client, &request, 1) == 1 && request == 'F' &&
                    write(channel.fileDescriptor, &request, 1) != 1) perror("Force shutdown");
                close(client);
            });
        });
        self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(self.timer, ^{ [weak idleElapsed]; });
        dispatch_resume(self.timer);
        NSMutableDictionary<NSString *, NSNumber *> *nodes = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"docker.sock", @"run.sock"]) {
            NSNumber *node = socketNode([self.home stringByAppendingPathComponent:name]);
            if (node) nodes[name] = node;
        }
        self.nodes = nodes;
        self.probing = [NSMutableSet set];
        self.prober = sl_listen(self.status, ^(int client) { [weak probe:client]; });
        sl_relay_ready(self.life, self);
    }];
}

- (void)finish {
    if (self.timer) dispatch_source_cancel(self.timer);
    if (self.listener) dispatch_source_cancel(self.listener);
    if (self.control) dispatch_source_cancel(self.control);
    if (self.runner) dispatch_source_cancel(self.runner);
    for (Probe *probe in self.probing.copy) [self reply:probe state:nil answer:nil];
    if (self.prober) dispatch_source_cancel(self.prober);
    int client;
    for (int left = SL_QUEUE; left && (client = accept(self.status, NULL, NULL)) >= 0; left--) [self turnAway:client];
    [self.shutdownChannel close];
    self.device = nil;
}
@end

bool sl_unix_socket(int fd) {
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

static NSString *watchedShare(VZVirtualMachineConfiguration *config) {
    for (VZVirtioFileSystemDeviceConfiguration *device in config.directorySharingDevices) {
        if (![device.tag isEqualToString:@"workspace"]) continue;
        VZSharedDirectory *directory = ((VZSingleDirectoryShare *)device.share).directory;
        return directory.isReadOnly ? directory.URL.path : nil;
    }
    return nil;
}

bool sl_run(VZVirtualMachineConfiguration *config, struct sl_life *life, int api, int stop, int tasks,
            const uint8_t *homePath, size_t homeSize, const uint8_t *hostPorts, size_t hostPortsSize) {
    NSString *home = sl_text(homePath, homeSize), *policy = sl_text(hostPorts, hostPortsSize);
    NSString *endpoint = [home stringByAppendingPathComponent:@"probe.sock"];
    int status = statusSocket(home, SL_QUEUE);
    NSNumber *owned = socketNode(endpoint);
    if (status < 0 || !owned) return false;
    Machine *delegate = [Machine new];
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
    vm.delegate = delegate;
    delegate.api = api;
    delegate.tasks = tasks;
    delegate.status = status;
    delegate.home = home;
    delegate.life = life;
    [vm startWithCompletionHandler:^(NSError *failure) {
        if (failure) {
            [delegate virtualMachine:vm didStopWithError:failure];
            return;
        }
        delegate.device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
        delegate.network = [[SLNetwork alloc] initWithDevice:delegate.device hostPorts:policy mac:config.networkDevices.firstObject.MACAddress];
        NSString *watched = watchedShare(config);
        if (watched) sl_watch(delegate.device, watched);
        [delegate waitForRelay:stop];
    }];
    CFRunLoopRun();
    if ([socketNode(endpoint) isEqual:owned]) {
        if (sl_wakeable(life)) close(statusSocket(home, 0));
        else unlink(endpoint.fileSystemRepresentation);
    }
    [delegate finish];
    vm.delegate = nil;
    return true;
}
