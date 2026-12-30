#import "transport.h"
#include "../guest/stream.h"
#include <sys/event.h>
#include <sys/ioctl.h>

static int ended;

@interface SLEngineStream : NSObject {
    struct sl_stream _stream;
    dispatch_source_t _events[SL_EVENTS];
    unsigned _enabled;
    BOOL _watching;
}
- (void)start:(int)client wire:(int)wire queue:(dispatch_queue_t)queue finished:(dispatch_block_t)finished;
@end

@implementation SLEngineStream
- (void)update {
    unsigned next = sl_pump(&_stream);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        unsigned bit = 1 << i;
        if (!next) {
            dispatch_source_cancel(_events[i]);
            if (!(_enabled & bit)) dispatch_resume(_events[i]);
        } else if ((next ^ _enabled) & bit) {
            if (next & bit) dispatch_resume(_events[i]);
            else dispatch_suspend(_events[i]);
        }
    }
    _enabled = next;
    BOOL watching = next >> SL_LOCAL_END & 1;
    if (watching == _watching) return;
    _watching = watching;
    struct kevent change;
    EV_SET(&change, _stream.local, EVFILT_READ, watching ? EV_ADD | EV_CLEAR : EV_DELETE, 0, 0, (__bridge void *)self);
    kevent(ended, &change, 1, NULL, 0, NULL);
}

- (void)localEnded {
    struct sockaddr_storage peer;
    socklen_t size = sizeof(peer);
    _stream.local_ended = true;
    _stream.local_gone = getpeername(_stream.local, (struct sockaddr *)&peer, &size) != 0;
    [self update];
}

- (void)start:(int)client wire:(int)wire queue:(dispatch_queue_t)queue finished:(dispatch_block_t)finished {
    _stream.local = client;
    _stream.wire = wire;
    dispatch_group_t group = dispatch_group_create();
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        dispatch_source_type_t type = i % 2 ? DISPATCH_SOURCE_TYPE_WRITE : DISPATCH_SOURCE_TYPE_READ;
        _events[i] = dispatch_source_create(type, i < SL_LOCAL_READ ? wire : client, 0, queue);
        dispatch_group_enter(group);
        dispatch_source_set_event_handler(_events[i], ^{ [self update]; });
        dispatch_source_set_cancel_handler(_events[i], ^{ dispatch_group_leave(group); });
    }
    [self update];
    dispatch_group_notify(group, dispatch_get_main_queue(), finished);
}
@end

void sl_engine(int client, VZVirtioSocketConnection *socket, dispatch_block_t finished) {
    static dispatch_queue_t queue;
    static dispatch_source_t endings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("supalight.engine", DISPATCH_QUEUE_SERIAL);
        ended = kqueue();
        endings = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, ended, 0, queue);
        dispatch_source_set_event_handler(endings, ^{
            struct kevent event;
            while (kevent(ended, NULL, 0, &event, 1, &(struct timespec){0}) == 1)
                if (event.flags & EV_EOF) [(__bridge SLEngineStream *)event.udata localEnded];
        });
        dispatch_resume(endings);
    });
    int wire = socket.fileDescriptor;
    dispatch_block_t done = ^{
        close(client);
        [socket close];
        finished();
    };
    int enable = 1;
    if (ioctl(client, FIONBIO, &enable) || ioctl(wire, FIONBIO, &enable)) return done();
    dispatch_async(queue, ^{ [[SLEngineStream new] start:client wire:wire queue:queue finished:done]; });
}
