#import "transport.h"
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

@class Machine;
struct sl_life;
bool sl_vmm_hand_over(int dialer, int fd, uint32_t port);
void sl_relay_ready(struct sl_life *life, Machine *machine);
void sl_shutdown_refused(struct sl_life *life, Machine *machine);
void sl_client_arrived(struct sl_life *life);
void sl_client_left(struct sl_life *life, Machine *machine);
void sl_idle_elapsed(const struct sl_life *life, Machine *machine);
void sl_idle_unanswered(const struct sl_life *life, Machine *machine);
void sl_idle_answered(struct sl_life *life, Machine *machine, uint64_t generation, bool idle);
void sl_stop_requested(struct sl_life *life, Machine *machine);
void sl_vm_failed(struct sl_life *life);

@interface Machine : NSObject
@property(nonatomic) struct sl_life *life;
@property(nonatomic) int api;
@property(nonatomic) int ready;
@property(nonatomic) SLNetwork *network;
@property(nonatomic) BOOL running;
@property(nonatomic) dispatch_source_t listener;
@property(nonatomic) dispatch_source_t control;
@property(nonatomic) SLConnection *shutdownChannel;
@property(nonatomic) dispatch_source_t timer;
@end

@implementation Machine
- (void)arm:(uint32_t)seconds {
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
}

- (void)listen {
    flock(self.ready, LOCK_EX);
    self.listener = sl_listen(self.api, dispatch_get_main_queue(), ^(int client) { sl_hand_over(client, 2375); });
}

- (void)part {
    flock(self.ready, LOCK_UN);
    dispatch_source_cancel(self.listener);
    self.listener = nil;
    sl_dial(2376, ^(SLConnection *socket) {
        if (!socket && self.running) {
            fprintf(stderr, "Shutdown: the guest did not answer\n");
            sl_shutdown_refused(self.life, self);
        }
        self.shutdownChannel = socket;
    });
}

- (void)askIdle:(uint64_t)generation {
    sl_dial(2377, ^(SLConnection *socket) {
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
    });
}

- (void)waitForRelay:(int)stop {
    sl_dial(2375, ^(SLConnection *socket) {
        if (!self.running) return;
        if (!socket) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ [self waitForRelay:stop]; });
            return;
        }
        [socket close];
        self.control = sl_listen(stop, dispatch_get_main_queue(), ^(int client) {
            SLConnection *channel = self.shutdownChannel;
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
    });
}

- (void)finish {
    if (self.timer) dispatch_source_cancel(self.timer);
    if (self.listener) dispatch_source_cancel(self.listener);
    if (self.control) dispatch_source_cancel(self.control);
    [self.shutdownChannel close];
    self.running = NO;
}
@end

static Machine *machine;

void sl_arrived(int fd) {
    SLConnection *guest = [[SLConnection alloc] initWithDescriptor:fd];
    dispatch_async(dispatch_get_main_queue(), ^{ [machine.network arrived:guest]; });
}

void sl_hand_over(int client, uint32_t port) {
    sl_client_arrived(machine.life);
    if (sl_vmm_hand_over(sl_dialer, client, port)) return;
    close(client);
    sl_client_left(machine.life, machine);
}

void sl_left(void) { dispatch_async(dispatch_get_main_queue(), ^{ sl_client_left(machine.life, machine); }); }

void sl_stopped(int status) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (status) {
            fprintf(stderr, "VM stopped: %d\n", status);
            sl_vm_failed(machine.life);
        }
        CFRunLoopStop(CFRunLoopGetMain());
    });
}

static NSString *text(const uint8_t *bytes, size_t size) {
    return [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
}

bool sl_run(struct sl_life *life, int dialer, int api, int stop, const uint8_t *home, size_t homeSize,
            const uint8_t *hostPorts, size_t hostPortsSize) {
    @autoreleasepool {
        int ready = open([text(home, homeSize) stringByAppendingPathComponent:@"ready.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (ready < 0) return false;
        sl_dialer = dialer;
        machine = [Machine new];
        machine.api = api;
        machine.ready = ready;
        machine.life = life;
        machine.running = YES;
        machine.network = [[SLNetwork alloc] initWithHostPorts:text(hostPorts, hostPortsSize)];
        sl_watch();
        [machine waitForRelay:stop];
        CFRunLoopRun();
        [machine finish];
        return true;
    }
}
