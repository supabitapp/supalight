#import "transport.h"
#include "../guest/share.h"
#include <CoreServices/CoreServices.h>
#include <dirent.h>
#include <fcntl.h>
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

static BOOL shared(const char *name) {
    static const char *const roots[] = {SL_SHARE_ROOTS};
    BOOL rooted = NO;
    for (size_t i = 0; i < sizeof(roots) / sizeof(*roots); i++) {
        size_t length = strlen(roots[i] + 1);
        rooted |= !strncmp(name, roots[i] + 1, length) && (!name[length] || name[length] == '/');
    }
    for (const char *part = name; rooted && part; part = strchr(part, '/') ? strchr(part, '/') + 1 : NULL) {
        size_t length = strcspn(part, "/");
        rooted = length && !(part[0] == '.' && (length == 1 || (length == 2 && part[1] == '.')));
    }
    return rooted;
}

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
    dispatch_source_t _incoming;
    FSEventStreamRef _stream;
    NSArray<NSString *> *_streamed;
    NSSet<NSString *> *_watched;
    NSMutableSet<NSString *> *_asking, *_covering;
    NSMutableDictionary<NSString *, NSData *> *_known;
    NSMutableDictionary<NSString *, NSSet<NSString *> *> *_listed;
    NSMutableData *_batch, *_asked;
    unsigned _behind;
}

- (instancetype)initWithDevice:(VZVirtioSocketDevice *)device {
    if (!(self = [super init])) return nil;
    _device = device;
    _known = [NSMutableDictionary dictionary];
    _listed = [NSMutableDictionary dictionary];
    _asking = [NSMutableSet set];
    _covering = [NSMutableSet set];
    _streamed = @[];
    _batch = [NSMutableData dataWithLength:sizeof(uint32_t)];
    _asked = [NSMutableData data];
    dispatch_queue_attr_t background = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _queue = dispatch_queue_create("supalight.share", background);
    _reader = dispatch_queue_create("supalight.share.reader", background);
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
}

- (void)forget {
    [_known removeAllObjects];
    [_listed removeAllObjects];
}

- (void)fallBehind {
    [self forget];
    _behind = 2;
}

- (void)leave {
    dispatch_source_cancel(_incoming);
    [_guest close];
    _guest = nil;
    [self fallBehind];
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

- (BOOL)note:(const char *)name in:(int)directory leaf:(const char *)leaf created:(BOOL)created reported:(BOOL)reported {
    NSString *key = @(name);
    if (!_guest || !key) return NO;
    struct stat now;
    struct sl_entry entry = {0}, before = {0};
    if (!fstatat(directory, leaf, &now, AT_SYMLINK_NOFOLLOW))
        entry = (struct sl_entry){now.st_ino, now.st_size, now.st_mtimespec, now.st_ctimespec,
                                  now.st_mode, now.st_uid, now.st_gid, 1, 0};
    BOOL folder = entry.present && S_ISDIR(entry.mode);
    NSData *earlier = _known[key];
    [earlier getBytes:&before length:sizeof(before)];
    entry.told = before.told;
    BOOL unchanged = earlier && !memcmp(&entry, &before, sizeof(entry));
    if (unchanged && (before.told || !reported)) return folder;
    BOOL same = before.present && entry.present && before.inode == entry.inode;
    BOOL attributes = same && (before.mode != entry.mode || before.owner != entry.owner || before.group != entry.group);
    entry.told = reported || earlier || !entry.present;
    if (_known.count >= SL_SHARE_KNOWN) [self forget];
    _known[key] = [NSData dataWithBytes:&entry length:sizeof(entry)];
    if (!entry.told || (same && folder && !attributes)) return folder;
    BOOL content = !same || !before.told || before.size != entry.size || before.modified.tv_sec != entry.modified.tv_sec ||
        before.modified.tv_nsec != entry.modified.tv_nsec;
    unsigned char intent = SL_SHARE_INTENT | (content ? SL_SHARE_CONTENT : SL_SHARE_ATTRIBUTES);
    if (attributes) intent |= SL_SHARE_ATTRIBUTES;
    if (created && entry.present && !before.present) intent |= SL_SHARE_CREATED;
    struct sl_share_state state = {entry.size, entry.modified.tv_sec * NSEC_PER_SEC + entry.modified.tv_nsec};
    size_t length = strlen(name) + 1;
    if (_batch.length + 1 + length + sizeof(state) > sizeof(uint32_t) + SL_SHARE_BATCH) [self send];
    [_batch appendBytes:&intent length:1];
    [_batch appendBytes:name length:length];
    [_batch appendBytes:&state length:sizeof(state)];
    return folder;
}

- (void)check:(const char *)name {
    char path[PATH_MAX], child[PATH_MAX];
    NSString *key = @(name);
    if (!key || !shared(name) || snprintf(path, sizeof(path), "/%s", name) >= (int)sizeof(path)) return;
    NSString *above = key.stringByDeletingLastPathComponent;
    int parent = open([@"/" stringByAppendingString:above].fileSystemRepresentation,
                      O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (parent < 0) return;
    [_asking addObject:key];
    BOOL folder = [self note:name in:parent leaf:key.lastPathComponent.fileSystemRepresentation created:NO reported:_behind];
    [_covering addObject:folder ? key : above];
    int listing = folder ? openat(parent, key.lastPathComponent.fileSystemRepresentation,
                                  O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1;
    close(parent);
    DIR *directory = listing < 0 ? NULL : fdopendir(listing);
    if (!directory) return;
    NSSet<NSString *> *earlier = _listed[key];
    NSMutableSet<NSString *> *entries = [NSMutableSet set];
    for (struct dirent *entry; (entry = readdir(directory));) {
        NSString *found = @(entry->d_name);
        if (!found || !strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..") ||
            snprintf(child, sizeof(child), "%s/%s", name, entry->d_name) >= (int)sizeof(child)) continue;
        [entries addObject:found];
        BOOL added = earlier && ![earlier containsObject:found];
        [self note:child in:listing leaf:entry->d_name created:added reported:added || _behind];
    }
    for (NSString *lost in earlier) {
        if ([entries containsObject:lost]) continue;
        const char *leaf = lost.fileSystemRepresentation;
        [self note:[key stringByAppendingPathComponent:lost].fileSystemRepresentation in:listing leaf:leaf created:NO reported:YES];
    }
    closedir(directory);
    _listed[key] = entries;
}

- (void)cover {
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    for (NSString *name in [_covering.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *path = [@"/" stringByAppendingString:name];
        if (!roots.count || ![path hasPrefix:[roots.lastObject stringByAppendingString:@"/"]]) [roots addObject:path];
    }
    if ([roots isEqual:_streamed]) return;
    FSEventStreamRef old = _stream;
    _stream = NULL;
    _streamed = roots;
    if (roots.count) {
        FSEventStreamContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
        _stream = FSEventStreamCreate(NULL, changed, &context, (__bridge CFArrayRef)roots,
            kFSEventStreamEventIdSinceNow, 0.02, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
        FSEventStreamSetDispatchQueue(_stream, _queue);
        FSEventStreamStart(_stream);
    }
    if (!old) return;
    FSEventStreamStop(old);
    FSEventStreamInvalidate(old);
    FSEventStreamRelease(old);
}

- (void)asked:(NSData *)data {
    [_asked appendData:data];
    while (_asked.length >= sizeof(uint32_t)) {
        const char *bytes = _asked.bytes;
        size_t size = ntohl(*(const uint32_t *)bytes), whole = sizeof(uint32_t) + size;
        if (size > SL_SHARE_BATCH) return [self leave];
        if (_asked.length < whole) break;
        if (size && bytes[whole - 1]) return [self leave];
        NSData *names = [_asked subdataWithRange:NSMakeRange(sizeof(uint32_t), size)];
        [_asked replaceBytesInRange:NSMakeRange(0, whole) withBytes:NULL length:0];
        const char *end = (const char *)names.bytes + size;
        for (const char *name = names.bytes; name < end; name += strlen(name) + 1) [self check:name];
        if (size) continue;
        _watched = _asking;
        [self cover];
        _asking = [NSMutableSet set];
        _covering = [NSMutableSet set];
        if (_behind) _behind--;
    }
    [self send];
}

- (void)changed:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags {
    FSEventStreamEventFlags seen = 0;
    for (size_t i = 0; i < count; i++) seen |= flags[i];
    if (seen & SL_SHARE_LOST) {
        fprintf(stderr, "Reporting every watched path after the Mac dropped changes\n");
        return [self fallBehind];
    }
    for (size_t i = 0; i < count; i++) {
        NSString *key = @(paths[i] + 1);
        if (!key || !([_watched containsObject:key] || [_watched containsObject:key.stringByDeletingLastPathComponent])) continue;
        [self note:paths[i] + 1 in:AT_FDCWD leaf:paths[i] created:!!(flags[i] & kFSEventStreamEventFlagItemCreated) reported:YES];
    }
    [self send];
}
@end

void sl_watch(VZVirtioSocketDevice *device) {
    static SLShare *share;
    share = [[SLShare alloc] initWithDevice:device];
    [share connect:50];
}
