#import "transport.h"
#include "../guest/share.h"
#include <CoreServices/CoreServices.h>
#include <dirent.h>
#include <fcntl.h>
#include <fts.h>
#include <sys/stat.h>
#include <unistd.h>

enum { SL_SHARE_KNOWN = 262144 };
static const FSEventStreamEventFlags SL_SHARE_LOST = kFSEventStreamEventFlagMustScanSubDirs |
    kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped;

struct sl_entry {
    uint64_t inode, size;
    struct timespec modified, changed;
    uint32_t mode, owner, group;
    uint16_t present, told;
};

@interface SLShare : NSObject
- (void)changed:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags;
@end

static void changed(ConstFSEventStreamRef __unused stream, void *info, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId __unused ids[]) {
    [(__bridge SLShare *)info changed:count paths:paths flags:flags];
}

@implementation SLShare {
    dispatch_queue_t _queue, _reader;
    VZVirtioSocketDevice *_device;
    VZVirtioSocketConnection *_guest;
    dispatch_source_t _incoming, _moved;
    FSEventStreamRef _stream;
    NSMutableDictionary<NSString *, NSData *> *_known;
    NSMutableDictionary<NSString *, NSSet<NSString *> *> *_listed;
    NSMutableData *_batch, *_asked;
    char _root[PATH_MAX];
    size_t _prefix;
    int _anchor;
    BOOL _behind, _abandoned;
}

- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device path:(NSString *)path {
    if (!(self = [super init]) || !realpath(path.fileSystemRepresentation, _root)) return nil;
    _anchor = open(_root, O_EVTONLY | O_DIRECTORY | O_CLOEXEC);
    if (_anchor < 0) return nil;
    _prefix = strlen(_root);
    _device = device;
    _known = [NSMutableDictionary dictionary];
    _listed = [NSMutableDictionary dictionary];
    _batch = [NSMutableData dataWithLength:sizeof(uint32_t)];
    _asked = [NSMutableData data];
    dispatch_queue_attr_t background = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _queue = dispatch_queue_create("supalight.share", background);
    _reader = dispatch_queue_create("supalight.share.reader", background);
    _moved = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, _anchor, DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE, _queue);
    dispatch_source_set_event_handler(_moved, ^{ [self abandon]; });
    dispatch_resume(_moved);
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
    dispatch_source_t incoming = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, wire, 0, _reader);
    dispatch_source_set_event_handler(incoming, ^{
        char data[SL_SHARE_BATCH];
        ssize_t count = recv(wire, data, sizeof(data), MSG_DONTWAIT);
        if (count < 0 && (errno == EAGAIN || errno == EINTR)) return;
        NSData *asked = count > 0 ? [NSData dataWithBytes:data length:count] : nil;
        if (!asked) dispatch_source_cancel(incoming);
        dispatch_async(self->_queue, ^{
            if (self->_guest != guest) return;
            if (asked) [self asked:asked];
            else [self leave];
        });
    });
    _incoming = incoming;
    dispatch_resume(incoming);
    if (!_stream && !_abandoned) {
        FSEventStreamContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
        _stream = FSEventStreamCreate(NULL, changed, &context, (__bridge CFArrayRef)@[@(_root)],
            kFSEventStreamEventIdSinceNow, 0.02,
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
        FSEventStreamSetDispatchQueue(_stream, _queue);
        FSEventStreamStart(_stream);
    }
    if (_behind) {
        [self forget];
        [self scan];
    }
    _behind = NO;
    [self send];
}

- (void)abandon {
    fprintf(stderr, "The shared directory moved, so its changes are no longer forwarded\n");
    dispatch_source_cancel(_moved);
    _abandoned = YES;
    if (_stream) FSEventStreamStop(_stream);
}

- (void)forget {
    [_known removeAllObjects];
    [_listed removeAllObjects];
}

- (void)leave {
    dispatch_source_cancel(_incoming);
    [_guest close];
    _guest = nil;
    _behind = YES;
    _batch.length = sizeof(uint32_t);
    _asked.length = 0;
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

- (BOOL)note:(const char *)path created:(BOOL)created folder:(BOOL)folder reported:(BOOL)reported {
    if (!_guest || _abandoned || strncmp(path, _root, _prefix) || path[_prefix] != '/' || !path[_prefix + 1]) return NO;
    const char *name = path + _prefix + 1;
    NSString *key = @(name);
    if (!key) return NO;
    struct stat now;
    struct sl_entry entry = {0}, before = {0};
    if (!lstat(path, &now)) entry = (struct sl_entry){now.st_ino, now.st_size, now.st_mtimespec, now.st_ctimespec,
                                                     now.st_mode, now.st_uid, now.st_gid, 1, 0};
    BOOL directory = entry.present && S_ISDIR(entry.mode);
    NSData *earlier = _known[key];
    [earlier getBytes:&before length:sizeof(before)];
    entry.told = before.told;
    BOOL unchanged = earlier && !memcmp(&entry, &before, sizeof(entry));
    if (unchanged && (before.told || !reported)) return directory;
    BOOL same = before.present && entry.present && before.inode == entry.inode;
    BOOL attributes = same && (before.mode != entry.mode || before.owner != entry.owner || before.group != entry.group);
    entry.told = reported || earlier || !entry.present;
    NSData *state = [NSData dataWithBytes:&entry length:sizeof(entry)];
    if (_known.count >= SL_SHARE_KNOWN) [self forget];
    _known[key] = state;
    if (!entry.told || (same && directory && !attributes)) return directory;
    unsigned char intent = SL_SHARE_INTENT;
    if (entry.present ? directory : before.present ? S_ISDIR(before.mode) : folder) intent |= SL_SHARE_DIRECTORY;
    BOOL content = !same || !before.told || before.size != entry.size || before.modified.tv_sec != entry.modified.tv_sec ||
        before.modified.tv_nsec != entry.modified.tv_nsec;
    intent |= content ? SL_SHARE_CONTENT : SL_SHARE_ATTRIBUTES;
    if (attributes) intent |= SL_SHARE_ATTRIBUTES;
    if (created && entry.present && !before.present) intent |= SL_SHARE_CREATED;
    size_t length = strlen(name) + 1;
    if (_batch.length + 1 + length > sizeof(uint32_t) + SL_SHARE_BATCH) [self send];
    [_batch appendBytes:&intent length:1];
    [_batch appendBytes:name length:length];
    return directory;
}

- (void)check:(const char *)name {
    char path[PATH_MAX], child[PATH_MAX];
    BOOL top = !strcmp(name, ".");
    if (snprintf(path, sizeof(path), top ? "%s" : "%s/%s", _root, name) >= (int)sizeof(path)) return;
    if (!top && ![self note:path created:NO folder:NO reported:NO]) return;
    NSString *key = @(name);
    DIR *directory = key ? opendir(path) : NULL;
    if (!directory) return;
    NSSet<NSString *> *earlier = _listed[key];
    NSMutableSet<NSString *> *entries = [NSMutableSet set];
    for (struct dirent *entry; (entry = readdir(directory));) {
        NSString *found = @(entry->d_name);
        if (!found || !strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..") ||
            snprintf(child, sizeof(child), "%s/%s", path, entry->d_name) >= (int)sizeof(child)) continue;
        [entries addObject:found];
        BOOL added = earlier && ![earlier containsObject:found];
        [self note:child created:added folder:NO reported:added];
    }
    closedir(directory);
    for (NSString *lost in earlier) {
        if ([entries containsObject:lost]) continue;
        [self note:[@(path) stringByAppendingPathComponent:lost].fileSystemRepresentation created:NO folder:NO reported:YES];
    }
    _listed[key] = entries;
}

- (void)asked:(NSData *)data {
    [_asked appendData:data];
    while (_asked.length >= sizeof(uint32_t)) {
        const char *bytes = _asked.bytes;
        size_t size = ntohl(*(const uint32_t *)bytes), whole = sizeof(uint32_t) + size;
        if (!size || size > SL_SHARE_BATCH) return [self leave];
        if (_asked.length < whole) break;
        if (bytes[whole - 1]) return [self leave];
        NSData *names = [_asked subdataWithRange:NSMakeRange(sizeof(uint32_t), size)];
        [_asked replaceBytesInRange:NSMakeRange(0, whole) withBytes:NULL length:0];
        const char *end = (const char *)names.bytes + size;
        for (const char *name = names.bytes; name < end; name += strlen(name) + 1) [self check:name];
    }
    [self send];
}

- (void)scan {
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    char *const roots[] = {_root, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT | FTS_XDEV, NULL);
    for (FTSENT *item; tree && (item = fts_read(tree));) {
        if (item->fts_info == FTS_DP || !item->fts_level) continue;
        NSString *key = @(item->fts_path + _prefix + 1);
        if (key) [found addObject:key];
        [self note:item->fts_path created:NO folder:NO reported:YES];
    }
    if (tree) fts_close(tree);
    for (NSString *key in _known.allKeys) {
        if ([found containsObject:key]) continue;
        [self note:[@(_root) stringByAppendingPathComponent:key].fileSystemRepresentation created:NO folder:NO reported:YES];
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
                folder:!!(flags[i] & kFSEventStreamEventFlagItemIsDir) reported:YES];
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
