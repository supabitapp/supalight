#include <linux/capability.h>
#include <linux/dcache.h>
#include <linux/fs.h>
#include <linux/fsnotify.h>
#include <linux/hash.h>
#include <linux/jiffies.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mount.h>
#include <linux/mutex.h>
#include <linux/namei.h>
#include <linux/pagemap.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/stringhash.h>
#include <linux/uaccess.h>
#include "fuse_i.h"
#include "share.h"

enum { SL_SHARE_LOOKUPS = 4096, SL_SHARE_CHANGES = 256, SL_SHARE_LOCAL_BITS = 12 };

struct change {
    struct path parent;
    struct dentry *entry;
    struct inode *directory, *before, *after;
    struct qstr name;
    struct sl_share_state mac;
    unsigned char intent;
};

struct local {
    const struct super_block *sb;
    unsigned long inode, when;
};

static const char *const roots[] = {SL_SHARE_ROOTS};
static DEFINE_MUTEX(batch);
static struct change changes[SL_SHARE_CHANGES];
static DEFINE_SPINLOCK(recent);
static struct local locals[1 << SL_SHARE_LOCAL_BITS];
static struct fsnotify_mark marks[ARRAY_SIZE(roots)];
static struct task_struct *applier;
static unsigned long window;
static unsigned int spent;
static unsigned long lookups, events, echoes, skipped, failed, refused;
module_param(lookups, ulong, 0444);
module_param(events, ulong, 0444);
module_param(echoes, ulong, 0444);
module_param(skipped, ulong, 0444);
module_param(failed, ulong, 0444);
module_param(refused, ulong, 0444);

static int changed_here(struct fsnotify_group *group, u32 mask, const void *data, int data_type, struct inode *dir,
                        const struct qstr *name, u32 cookie, struct fsnotify_iter_info *info)
{
    struct inode *inode = fsnotify_data_inode(data, data_type);

    if (current == READ_ONCE(applier) || !inode || !S_ISREG(inode->i_mode)) return 0;
    if (mask & FS_CREATE) inode_has_no_xattr(inode);
    spin_lock(&recent);
    locals[hash_long(inode->i_ino, SL_SHARE_LOCAL_BITS)] = (struct local){inode->i_sb, inode->i_ino, jiffies};
    spin_unlock(&recent);
    return 0;
}

static bool changed_locally(const struct inode *inode)
{
    struct local *slot = &locals[hash_long(inode->i_ino, SL_SHARE_LOCAL_BITS)];
    bool found;

    spin_lock(&recent);
    found = slot->sb == inode->i_sb && slot->inode == inode->i_ino && time_before(jiffies, slot->when + 2 * HZ);
    if (found) slot->sb = NULL;
    spin_unlock(&recent);
    return found;
}

static bool settled(const struct change *change)
{
    struct inode *inode = change->after;
    struct timespec64 modified;

    if (!inode) return !change->before;
    if (change->before != inode || !S_ISREG(inode->i_mode)) return false;
    modified = inode_get_mtime(inode);
    return inode_is_open_for_write(inode) || i_size_read(inode) != change->mac.size ||
        timespec64_to_ns(&modified) != change->mac.modified || changed_locally(inode);
}

static void pace(unsigned int cost)
{
    if (time_after_eq(jiffies, window + HZ)) {
        window = jiffies;
        spent = 0;
    }
    if (spent && spent + cost > SL_SHARE_LOOKUPS) {
        schedule_timeout_killable(window + HZ - jiffies);
        window = jiffies;
        spent = 0;
    }
    spent += cost;
    lookups += cost;
}

static bool clean(const char *path)
{
    if (*path == '/') return false;
    while (*path) {
        size_t length = strcspn(path, "/");

        if (!length || (path[0] == '.' && (length == 1 || (length == 2 && path[1] == '.')))) return false;
        path += length;
        if (*path == '/' && !*++path) return false;
    }
    return true;
}

static unsigned int parts(const char *path)
{
    unsigned int count = 1;

    while ((path = strchr(path, '/'))) {
        path++;
        count++;
    }
    return count;
}

static struct inode *held(struct dentry *dentry)
{
    struct inode *inode;

    spin_lock(&dentry->d_lock);
    inode = d_inode(dentry);
    if (inode) ihold(inode);
    spin_unlock(&dentry->d_lock);
    return inode;
}

static struct dentry *cached(struct dentry *directory, const char *name, size_t length)
{
    struct qstr part = QSTR_INIT(name, length);

    part.hash = full_name_hash(directory, name, length);
    return d_lookup(directory, &part);
}

static struct dentry *deepest(struct dentry *root, const char *path, const char **rest)
{
    struct dentry *directory = dget(root);

    while (*path) {
        size_t length = strcspn(path, "/");
        struct dentry *next = cached(directory, path, length);

        if (!next || !d_is_dir(next)) {
            dput(next);
            break;
        }
        dput(directory);
        directory = next;
        path += length + (path[length] == '/');
    }
    *rest = path;
    return directory;
}

static int parent_of(const struct path *root, const char *path, struct path *parent)
{
    const char *rest;
    struct dentry *nearest = deepest(root->dentry, path, &rest);
    int ret;

    if (!*rest) {
        parent->mnt = mntget(root->mnt);
        parent->dentry = nearest;
        return 0;
    }
    pace(parts(rest));
    ret = vfs_path_lookup(nearest, root->mnt, rest, LOOKUP_DIRECTORY | LOOKUP_NO_SYMLINKS | LOOKUP_NO_XDEV, parent);
    dput(nearest);
    return ret;
}

static void release(struct change *change)
{
    iput(change->before);
    iput(change->after);
    iput(change->directory);
    dput(change->entry);
    path_put(&change->parent);
    memset(change, 0, sizeof(*change));
}

static int refresh(const struct path *root, char *path, struct change *change)
{
    char *name = strrchr(path, '/');
    struct dentry *known;
    struct path after;
    int ret;

    if (name) *name++ = '\0';
    else name = path;
    ret = parent_of(root, name == path ? "" : path, &change->parent);
    if (ret) return ret;
    change->name = (struct qstr)QSTR_INIT(name, strlen(name));
    change->directory = held(change->parent.dentry);
    if (!change->directory) return -ENOENT;
    known = cached(change->parent.dentry, name, change->name.len);
    if (!known && !READ_ONCE(change->directory->i_fsnotify_mask)) return -ENOENT;
    if (known) {
        change->before = held(known);
        dput(known);
    }
    pace(2);
    ret = vfs_path_lookup(change->parent.dentry, change->parent.mnt, name, LOOKUP_REVAL | LOOKUP_NO_XDEV, &after);
    if (ret && ret != -ENOENT) return ret;
    if (!ret) {
        change->after = held(after.dentry);
        change->entry = dget(after.dentry);
        path_put(&after);
    }
    if (settled(change)) return -EALREADY;
    if (change->after && S_ISREG(change->after->i_mode) &&
        (change->intent & SL_SHARE_CONTENT || change->before != change->after))
        invalidate_inode_pages2(change->after->i_mapping);
    return 0;
}

static const struct path *rooted(const struct path *bases, char **path)
{
    unsigned int index;

    for (index = 0; index < ARRAY_SIZE(roots); index++) {
        size_t length = strlen(roots[index] + 1);

        if (strncmp(*path, roots[index] + 1, length) || (*path)[length] != '/') continue;
        *path += length + 1;
        return &bases[index];
    }
    return NULL;
}

static int based(struct path *bases)
{
    unsigned int index;
    int ret = 0;

    for (index = 0; index < ARRAY_SIZE(roots) && !ret; index++) {
        ret = kern_path(roots[index], LOOKUP_DIRECTORY, &bases[index]);
        if (ret) break;
        if (strcmp(bases[index].dentry->d_sb->s_type->name, "virtiofs")) ret = -EINVAL;
    }
    if (ret) while (index--) path_put(&bases[index]);
    return ret;
}

static void named(const struct change *change, u32 mask, struct inode *subject, u32 cookie)
{
    fsnotify_name(mask, subject, FSNOTIFY_EVENT_INODE, change->directory, &change->name, cookie);
    events++;
}

static void child(const struct change *change, u32 mask)
{
    fsnotify_dentry(change->entry, mask);
    events++;
}

static void announce(const struct change *change)
{
    bool folder = S_ISDIR((change->after ?: change->before)->i_mode);
    bool regular = change->after && S_ISREG(change->after->i_mode);
    bool content = regular && change->intent & SL_SHARE_CONTENT;
    u32 kind = folder ? FS_ISDIR : 0;

    if (!change->after) {
        fsnotify_inode(change->before, FS_DELETE_SELF);
        named(change, FS_DELETE | kind, change->before, 0);
    } else if (change->before && change->before != change->after) {
        fsnotify_inode(change->before, FS_MOVE_SELF);
        named(change, FS_MOVED_TO | kind, change->after, fsnotify_get_cookie());
    } else if (!change->before && (!regular || change->intent & SL_SHARE_CREATED)) {
        named(change, FS_CREATE | kind, change->after, 0);
        if (content) child(change, FS_CLOSE_WRITE);
    } else if (content) {
        child(change, FS_MODIFY);
        child(change, FS_CLOSE_WRITE);
    } else if (change->intent & SL_SHARE_ATTRIBUTES) {
        child(change, FS_ATTRIB);
    }
}

static ssize_t apply(struct file *file, const char __user *input, size_t size, loff_t *offset)
{
    struct path bases[ARRAY_SIZE(roots)];
    char *records, *record, *next, *end;
    unsigned int count, index;
    ssize_t ret;

    if (!size || size > SL_SHARE_BATCH) return -EINVAL;
    records = memdup_user_nul(input, size);
    if (IS_ERR(records)) return PTR_ERR(records);
    end = records + size;
    ret = mutex_lock_killable(&batch);
    if (ret) goto free;
    ret = based(bases);
    if (ret) goto unlock;
    WRITE_ONCE(applier, current);
    for (record = records; record < end;) {
        for (count = 0; record < end && count < SL_SHARE_CHANGES; record = next) {
            struct change *change = &changes[count];
            char *path = record + 1;
            const struct path *root;
            int found;

            next = path + strlen(path) + 1 + sizeof(change->mac);
            if (next > end) {
                refused++;
                break;
            }
            root = clean(path) ? rooted(bases, &path) : NULL;
            if ((record[0] & ~SL_SHARE_BITS) != SL_SHARE_INTENT || !root) {
                refused++;
                continue;
            }
            change->intent = record[0];
            memcpy(&change->mac, next - sizeof(change->mac), sizeof(change->mac));
            found = refresh(root, path, change);
            if (!found) {
                count++;
                continue;
            }
            release(change);
            if (found == -EALREADY) echoes++;
            else if (found == -ENOENT || found == -ELOOP || found == -EXDEV || found == -ENOTDIR) skipped++;
            else failed++;
        }
        for (index = 0; index < count; index++) {
            announce(&changes[index]);
            release(&changes[index]);
        }
        if (next > end) break;
    }
    WRITE_ONCE(applier, NULL);
    for (index = 0; index < ARRAY_SIZE(roots); index++) path_put(&bases[index]);
    ret = size;
unlock:
    mutex_unlock(&batch);
free:
    kfree(records);
    return ret;
}

static size_t located(struct inode *inode, const char *root, char *scratch, char *names, size_t space)
{
    struct dentry *alias = d_find_any_alias(inode);
    char *name = alias ? dentry_path_raw(alias, scratch, PATH_MAX) : NULL;
    size_t length = IS_ERR_OR_NULL(name) ? 0 : strlen(name), prefix = strlen(root);

    dput(alias);
    if (!length) return 0;
    if (length == 1) length = 0;
    if (prefix + length + 1 > space) return SIZE_MAX;
    memcpy(names, root, prefix);
    memcpy(names + prefix, name, length);
    names[prefix + length] = '\0';
    return prefix + length + 1;
}

static ssize_t watched(struct file *file, char __user *output, size_t size, loff_t *offset)
{
    struct path bases[ARRAY_SIZE(roots)];
    char *names, *scratch;
    unsigned int index;
    size_t used = 0;
    loff_t seen = 0;
    bool full = false;
    ssize_t ret;

    size = min_t(size_t, size, SL_SHARE_BATCH);
    names = kvmalloc(size + PATH_MAX, GFP_KERNEL);
    if (!names) return -ENOMEM;
    scratch = names + size;
    ret = based(bases);
    if (ret) goto free;
    for (index = 0; index < ARRAY_SIZE(roots) && !full; index++) {
        struct super_block *sb = bases[index].dentry->d_sb;
        struct inode *inode, *kept = NULL;

        spin_lock(&sb->s_inode_list_lock);
        list_for_each_entry(inode, &sb->s_inodes, i_sb_list) {
            size_t length;

            if (!READ_ONCE(inode->i_fsnotify_mask) || seen++ < *offset) continue;
            spin_lock(&inode->i_lock);
            if (inode_state_read(inode) & (I_FREEING | I_WILL_FREE | I_NEW)) {
                spin_unlock(&inode->i_lock);
                continue;
            }
            __iget(inode);
            spin_unlock(&inode->i_lock);
            spin_unlock(&sb->s_inode_list_lock);
            iput(kept);
            kept = inode;
            length = located(inode, roots[index] + 1, scratch, names + used, size - used);
            full = length == SIZE_MAX;
            if (!full) used += length;
            cond_resched();
            spin_lock(&sb->s_inode_list_lock);
            if (full) {
                seen--;
                break;
            }
        }
        spin_unlock(&sb->s_inode_list_lock);
        iput(kept);
    }
    for (index = 0; index < ARRAY_SIZE(roots); index++) path_put(&bases[index]);
    *offset = used ? seen : 0;
    ret = copy_to_user(output, names, used) ? -EFAULT : used;
free:
    kvfree(names);
    return ret;
}

static int admit(struct inode *inode, struct file *file)
{
    return capable(CAP_SYS_ADMIN) ? 0 : -EPERM;
}

static const struct file_operations operations = {
    .owner = THIS_MODULE,
    .open = admit,
    .read = watched,
    .write = apply,
};

static struct miscdevice refresher = {
    .minor = MISC_DYNAMIC_MINOR,
    .name = "refresh",
    .fops = &operations,
    .mode = 0600,
};

static void unmarked(struct fsnotify_mark *mark)
{
}

static const struct fsnotify_ops local_changes = {
    .handle_event = changed_here,
    .free_mark = unmarked,
};

static void quicken(struct super_block *sb)
{
    struct fuse_conn *connection = get_fuse_conn_super(sb);

    sb->s_bdi->ra_pages = SZ_512K >> PAGE_SHIFT;
    sb->s_flags |= SB_NOSEC;
    if (connection->no_lock) connection->no_flush = 1;
}

static int __init start(void)
{
    struct path bases[ARRAY_SIZE(roots)];
    struct fsnotify_group *group;
    unsigned int index, marked = 0;
    int ret = based(bases);

    if (ret) return ret;
    group = fsnotify_alloc_group(&local_changes, 0);
    ret = PTR_ERR_OR_ZERO(group);
    for (index = 0; index < ARRAY_SIZE(roots) && !ret; index++) {
        quicken(bases[index].dentry->d_sb);
        fsnotify_init_mark(&marks[index], group);
        marks[index].mask = FS_MODIFY | FS_ATTRIB | FS_CLOSE_WRITE | FS_CREATE | FS_MOVED_TO;
        ret = fsnotify_add_mark(&marks[index], bases[index].dentry->d_sb, FSNOTIFY_OBJ_TYPE_SB, 0);
        if (!ret) marked++;
    }
    if (!ret) ret = misc_register(&refresher);
    for (index = 0; index < ARRAY_SIZE(roots); index++) path_put(&bases[index]);
    if (ret && !IS_ERR(group)) {
        while (marked--) {
            fsnotify_destroy_mark(&marks[marked], group);
            fsnotify_put_mark(&marks[marked]);
        }
        fsnotify_put_group(group);
        fsnotify_wait_marks_destroyed();
    }
    return ret;
}
module_init(start);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Refresh shared paths after host changes and notify their watchers");
