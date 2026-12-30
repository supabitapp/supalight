#import "transport.h"
#include "../guest/share.h"
#include <CoreServices/CoreServices.h>
#include <fcntl.h>
#include <fts.h>
#include <sys/stat.h>
#include <unistd.h>

enum { SL_SHARE_KNOWN = 262144 };
static const FSEventStreamEventFlags SL_SHARE_LOST = kFSEventStreamEventFlagMustScanSubDirs |
    kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped;

struct sl_entry {
    ino_t inode;
    off_t size;
    struct timespec modified, changed;
    mode_t mode;
    uid_t owner;
    gid_t group;
};

@interface SLShare : NSObject
- (void)changed:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags;
@end

static void changed(ConstFSEventStreamRef __unused stream, void *info, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId __unused ids[]) {
    [(__bridge SLShare *)info changed:count paths:paths flags:flags];
}

@implementation SLShare {
    dispatch_queue_t _queue;
    VZVirtioSocketDevice *_device;
    VZVirtioSocketConnection *_guest;
    dispatch_source_t _closed, _moved;
    FSEventStreamRef _stream;
    NSMutableDictionary<NSString *, NSData *> *_known;
    NSMutableData *_batch;
    char _root[PATH_MAX];
    size_t _prefix;
    int _anchor;
    BOOL _behind;
}

- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device path:(NSString *)path {
    if (!(self = [super init]) || !realpath(path.fileSystemRepresentation, _root)) return nil;
    _anchor = open(_root, O_EVTONLY | O_DIRECTORY | O_CLOEXEC);
    if (_anchor < 0) return nil;
    _prefix = strlen(_root);
    _device = device;
    _known = [NSMutableDictionary dictionary];
    _batch = [NSMutableData dataWithLength:sizeof(uint32_t)];
    _queue = dispatch_queue_create("supalight.share",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    return self;
}

- (void)connect:(unsigned)delay {
    [_device connectToPort:SL_SHARE_PORT completionHandler:^(VZVirtioSocketConnection *guest, NSError *__unused error) {
        if (guest) {
            dispatch_async(self->_queue, ^{ [self follow:guest]; });
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(),
                       ^{ [self connect:MIN(delay * 2, 2000)]; });
    }];
}

- (void)follow:(VZVirtioSocketConnection *)guest {
    int wire = guest.fileDescriptor;
    _guest = guest;
    fcntl(wire, F_SETFL, fcntl(wire, F_GETFL) & ~O_NONBLOCK);
    _closed = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, wire, 0, _queue);
    dispatch_source_set_event_handler(_closed, ^{ if (self->_guest == guest) [self leave]; });
    dispatch_resume(_closed);
    if (!_stream) {
        FSEventStreamContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
        _stream = FSEventStreamCreate(NULL, changed, &context, (__bridge CFArrayRef)@[@(_root)],
            kFSEventStreamEventIdSinceNow, 0.02,
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
        FSEventStreamSetDispatchQueue(_stream, _queue);
        FSEventStreamStart(_stream);
        _moved = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, _anchor, DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE, _queue);
        dispatch_source_set_event_handler(_moved, ^{ [self abandon]; });
        dispatch_resume(_moved);
    }
    if (_behind) {
        [_known removeAllObjects];
        [self scan];
    }
    _behind = NO;
    [self send];
}

- (void)abandon {
    fprintf(stderr, "The shared directory moved, so its changes are no longer forwarded\n");
    dispatch_source_cancel(_moved);
    FSEventStreamStop(_stream);
}

- (void)leave {
    dispatch_source_cancel(_closed);
    [_guest close];
    _guest = nil;
    _behind = YES;
    _batch.length = sizeof(uint32_t);
    dispatch_async(dispatch_get_main_queue(), ^{ [self connect:50]; });
}

- (void)send {
    size_t size = _batch.length - sizeof(uint32_t);
    if (!size || !_guest) return;
    *(uint32_t *)_batch.mutableBytes = htonl((uint32_t)size);
    const char *next = _batch.bytes;
    for (size_t left = _batch.length; left;) {
        ssize_t sent = write(_guest.fileDescriptor, next, left);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return [self leave];
        next += sent;
        left -= sent;
    }
    _batch.length = sizeof(uint32_t);
}

- (void)note:(const char *)path created:(BOOL)created folder:(BOOL)folder {
    if (!_guest || strncmp(path, _root, _prefix) || path[_prefix] != '/' || !path[_prefix + 1]) return;
    const char *name = path + _prefix + 1;
    NSString *key = @(name);
    if (!key) return;
    struct stat now;
    struct sl_entry entry = {0};
    BOOL present = !lstat(path, &now);
    if (present) entry = (struct sl_entry){now.st_ino, now.st_size, now.st_mtimespec, now.st_ctimespec,
                                           now.st_mode, now.st_uid, now.st_gid};
    NSData *state = present ? [NSData dataWithBytes:&entry length:sizeof(entry)] : NSData.data;
    NSData *earlier = _known[key];
    if ([earlier isEqualToData:state]) return;
    struct sl_entry before = {0};
    if (earlier.length) memcpy(&before, earlier.bytes, sizeof(before));
    unsigned char intent = SL_SHARE_INTENT;
    BOOL same = earlier.length && present && before.inode == entry.inode;
    BOOL attributes = same && (before.mode != entry.mode || before.owner != entry.owner || before.group != entry.group);
    if (present ? S_ISDIR(now.st_mode) : earlier.length ? S_ISDIR(before.mode) : folder) intent |= SL_SHARE_DIRECTORY;
    if (same && S_ISDIR(now.st_mode) && !attributes) {
        _known[key] = state;
        return;
    }
    BOOL content = !same || before.size != entry.size || before.modified.tv_sec != entry.modified.tv_sec ||
        before.modified.tv_nsec != entry.modified.tv_nsec;
    intent |= content ? SL_SHARE_CONTENT : SL_SHARE_ATTRIBUTES;
    if (attributes) intent |= SL_SHARE_ATTRIBUTES;
    if (created && present && !earlier.length) intent |= SL_SHARE_CREATED;
    if (_known.count >= SL_SHARE_KNOWN) [_known removeAllObjects];
    _known[key] = state;
    size_t length = strlen(name) + 1;
    if (_batch.length + 1 + length > sizeof(uint32_t) + SL_SHARE_BATCH) [self send];
    [_batch appendBytes:&intent length:1];
    [_batch appendBytes:name length:length];
}

- (void)scan {
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    char *const roots[] = {_root, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT | FTS_XDEV, NULL);
    for (FTSENT *item; tree && (item = fts_read(tree));) {
        if (item->fts_info == FTS_DP || !item->fts_level) continue;
        NSString *key = @(item->fts_path + _prefix + 1);
        if (key) [found addObject:key];
        [self note:item->fts_path created:NO folder:NO];
    }
    if (tree) fts_close(tree);
    for (NSString *key in _known.allKeys) {
        if ([found containsObject:key]) continue;
        [self note:[@(_root) stringByAppendingPathComponent:key].fileSystemRepresentation created:NO folder:NO];
    }
}

- (void)changed:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags {
    FSEventStreamEventFlags seen = 0;
    for (size_t i = 0; i < count; i++) seen |= flags[i];
    if (seen & SL_SHARE_LOST) {
        fprintf(stderr, "Rescanning the shared directory after the Mac dropped changes\n");
        [self scan];
    } else {
        for (size_t i = 0; i < count; i++) {
            [self note:paths[i] created:!!(flags[i] & kFSEventStreamEventFlagItemCreated)
                folder:!!(flags[i] & kFSEventStreamEventFlagItemIsDir)];
        }
    }
    [self send];
}
@end

void sl_watch(VZVirtioSocketDevice *device, NSString *path) {
    static SLShare *share;
    share = [[SLShare alloc] initWithDevice:device path:path];
    [share connect:50];
}
