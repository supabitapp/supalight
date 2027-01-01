#import "transport.h"
#import "native.h"
#include <fcntl.h>
#include <sys/file.h>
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

@interface Machine : NSObject <VZVirtualMachineDelegate>
@property(nonatomic) struct sl_life *life;
@property(nonatomic) int api;
@property(nonatomic) int ready;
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

- (void)accept:(int)client {
    sl_client_arrived(self.life);
    dispatch_block_t finished = ^{ sl_client_left(self.life, self); };
    [self.device connectToPort:2375 completionHandler:^(VZVirtioSocketConnection *socket, NSError *__unused error) {
        if (socket) return sl_engine(client, socket, finished);
        close(client);
        finished();
    }];
}

- (void)listen {
    flock(self.ready, LOCK_EX);
    self.listener = sl_listen(self.api, dispatch_get_main_queue(), ^(int client) { [self accept:client]; });
}

- (void)part {
    flock(self.ready, LOCK_UN);
    dispatch_source_cancel(self.listener);
    self.listener = nil;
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
        self.control = sl_listen(stop, dispatch_get_main_queue(), ^(int client) {
            VZVirtioSocketConnection *channel = self.shutdownChannel;
            sl_stop_requested(self.life, self);
            sl_ready(client, DISPATCH_SOURCE_TYPE_READ, ^{
                char request;
                if (channel && read(client, &request, 1) == 1 && request == 'F' &&
                    write(channel.fileDescriptor, &request, 1) != 1) perror("Force shutdown");
                close(client);
            });
        });
        self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(self.timer, ^{ sl_idle_elapsed(self.life, self); });
        dispatch_resume(self.timer);
        sl_relay_ready(self.life, self);
    }];
}

- (void)finish {
    if (self.timer) dispatch_source_cancel(self.timer);
    if (self.listener) dispatch_source_cancel(self.listener);
    if (self.control) dispatch_source_cancel(self.control);
    [self.shutdownChannel close];
    self.device = nil;
}
@end

bool sl_run(VZVirtualMachineConfiguration *config, struct sl_life *life, int api, int stop,
            const uint8_t *homePath, size_t homeSize, const uint8_t *hostPorts, size_t hostPortsSize) {
    NSString *home = sl_text(homePath, homeSize), *policy = sl_text(hostPorts, hostPortsSize);
    int ready = open([home stringByAppendingPathComponent:@"ready.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (ready < 0) return false;
    Machine *delegate = [Machine new];
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
    vm.delegate = delegate;
    delegate.api = api;
    delegate.ready = ready;
    delegate.life = life;
    [vm startWithCompletionHandler:^(NSError *failure) {
        if (failure) {
            [delegate virtualMachine:vm didStopWithError:failure];
            return;
        }
        delegate.device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
        delegate.network = [[SLNetwork alloc] initWithDevice:delegate.device hostPorts:policy mac:config.networkDevices.firstObject.MACAddress];
        sl_watch(delegate.device);
        [delegate waitForRelay:stop];
    }];
    CFRunLoopRun();
    [delegate finish];
    vm.delegate = nil;
    return true;
}
