#include <linux/capability.h>
#include <linux/dcache.h>
#include <linux/fs.h>
#include <linux/fsnotify.h>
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
#include "share.h"

#define SL_SHARE_ROOT "/mnt/share"

enum { SL_SHARE_LOOKUPS = 4096, SL_SHARE_CHANGES = 256 };

struct change {
    struct path parent;
    struct dentry *entry;
    struct inode *directory, *before, *after;
    struct qstr name;
    unsigned char intent;
};

static DEFINE_MUTEX(batch);
static struct change changes[SL_SHARE_CHANGES];
static unsigned long window;
static unsigned int spent;
static unsigned long lookups, events, skipped, failed, refused;
module_param(lookups, ulong, 0444);
module_param(events, ulong, 0444);
module_param(skipped, ulong, 0444);
module_param(failed, ulong, 0444);
module_param(refused, ulong, 0444);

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

static int refresh(const struct path *root, char *record, struct change *change)
{
    char *path = record + 1, *name = strrchr(path, '/');
    struct dentry *known;
    struct path after;
    int ret;

    change->intent = record[0];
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
    if (ret == -ENOENT) return 0;
    if (ret) return ret;
    change->after = held(after.dentry);
    change->entry = dget(after.dentry);
    path_put(&after);
    if (change->after && S_ISREG(change->after->i_mode) &&
        (change->intent & SL_SHARE_CONTENT || change->before != change->after))
        invalidate_inode_pages2(change->after->i_mapping);
    return 0;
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
    struct inode *subject = change->after ?: change->before;
    bool folder = subject ? S_ISDIR(subject->i_mode) : change->intent & SL_SHARE_DIRECTORY;
    bool regular = change->after && S_ISREG(change->after->i_mode);
    bool content = regular && change->intent & SL_SHARE_CONTENT;
    u32 kind = folder ? FS_ISDIR : 0;

    if (!change->after) {
        if (change->before) fsnotify_inode(change->before, FS_DELETE_SELF);
        named(change, FS_DELETE | kind, change->before ?: change->directory, 0);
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
    struct path root;
    char *records, *record, *next;
    unsigned int count, index;
    ssize_t ret;

    if (!size || size > SL_SHARE_BATCH) return -EINVAL;
    records = memdup_user_nul(input, size);
    if (IS_ERR(records)) return PTR_ERR(records);
    ret = records[size - 1] ? -EINVAL : mutex_lock_killable(&batch);
    if (ret) goto free;
    ret = kern_path(SL_SHARE_ROOT, LOOKUP_DIRECTORY, &root);
    if (ret) goto unlock;
    ret = -EINVAL;
    if (strcmp(root.dentry->d_sb->s_type->name, "virtiofs") || !sb_rdonly(root.dentry->d_sb)) goto put;
    for (record = records; record < records + size;) {
        bool watched = fsnotify_sb_has_watchers(root.dentry->d_sb);

        for (count = 0; record < records + size && count < SL_SHARE_CHANGES; record = next) {
            int found;

            next = record + strlen(record) + 1;
            if ((record[0] & ~SL_SHARE_BITS) != SL_SHARE_INTENT || !record[1] || !clean(record + 1)) {
                refused++;
                continue;
            }
            if (!watched) {
                skipped++;
                continue;
            }
            found = refresh(&root, record, &changes[count]);
            if (!found) {
                count++;
                continue;
            }
            release(&changes[count]);
            if (found == -ENOENT || found == -ELOOP || found == -EXDEV || found == -ENOTDIR) skipped++;
            else failed++;
        }
        for (index = 0; index < count; index++) {
            announce(&changes[index]);
            release(&changes[index]);
        }
    }
    ret = size;
put:
    path_put(&root);
unlock:
    mutex_unlock(&batch);
free:
    kfree(records);
    return ret;
}

static size_t located(struct inode *inode, char *scratch, char *names, size_t space)
{
    struct dentry *alias = d_find_any_alias(inode);
    char *name = alias ? dentry_path_raw(alias, scratch, PATH_MAX) : NULL;
    size_t length = IS_ERR_OR_NULL(name) ? 0 : strlen(name);

    dput(alias);
    if (!length) return 0;
    if (length == 1) name = "/.";
    if (length + (length == 1) > space) return SIZE_MAX;
    memcpy(names, name + 1, length + (length == 1));
    return length + (length == 1);
}

static ssize_t watched(struct file *file, char __user *output, size_t size, loff_t *offset)
{
    struct path root;
    struct super_block *sb;
    struct inode *inode, *kept = NULL;
    char *names, *scratch;
    size_t used = 0;
    loff_t seen = 0;
    bool full = false;
    ssize_t ret;

    size = min_t(size_t, size, SL_SHARE_BATCH);
    names = kvmalloc(size + PATH_MAX, GFP_KERNEL);
    if (!names) return -ENOMEM;
    scratch = names + size;
    ret = kern_path(SL_SHARE_ROOT, LOOKUP_DIRECTORY, &root);
    if (ret) goto free;
    sb = root.dentry->d_sb;
    if (strcmp(sb->s_type->name, "virtiofs") || !sb_rdonly(sb) || !fsnotify_sb_has_watchers(sb)) goto put;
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
        length = located(inode, scratch, names + used, size - used);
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
    *offset = used ? seen : 0;
    ret = copy_to_user(output, names, used) ? -EFAULT : used;
put:
    path_put(&root);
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
module_misc_device(refresher);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Refresh shared paths after host changes and notify their watchers");
