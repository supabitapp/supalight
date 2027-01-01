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
#include <linux/xarray.h>
#include "fuse_i.h"
#include "share.h"

enum { LOOKUPS_A_SECOND = 4096, CHANGES_A_ROUND = 256, LOCAL_BITS = 12, ECHO_SECONDS = 2, NAMES_A_FILE = 8 };

struct local {
    const struct super_block *sb;
    unsigned long inode, name, when;
    struct sl_share_state state;
};

struct change {
    struct path parent;
    struct dentry *entry;
    struct inode *directory, *before, *after;
    struct qstr name;
    struct sl_share_state mac;
    unsigned char intent;
};

static const char *const roots[] = {SL_SHARE_ROOTS};
static struct path shares[ARRAY_SIZE(roots)];
static struct fsnotify_mark marks[ARRAY_SIZE(roots)];
static const struct sl_share_state unknown;
static DEFINE_SPINLOCK(recent);
static struct local locals[1 << LOCAL_BITS];
static DEFINE_MUTEX(batch);
static struct change changes[CHANGES_A_ROUND];
static struct task_struct *applier;
static struct xarray remembered[ARRAY_SIZE(roots)];
static unsigned long window;
static unsigned int spent;

static struct sl_share_state state_of(struct inode *inode)
{
    struct timespec64 modified = inode_get_mtime(inode), changed = inode_get_ctime(inode);

    return (struct sl_share_state){i_size_read(inode), timespec64_to_ns(&modified), timespec64_to_ns(&changed)};
}

static bool in_state(struct inode *inode, const struct sl_share_state *state)
{
    struct sl_share_state now = state_of(inode);

    return !memcmp(&now, state, sizeof(now));
}

static bool watched(const struct inode *inode)
{
    return inode && READ_ONCE(inode->i_fsnotify_mask);
}

static unsigned long name_key(const struct qstr *name)
{
    return name ? full_name_hash(NULL, name->name, name->len) | 1 : 0;
}

static struct local *slot(const struct inode *inode, unsigned long name)
{
    return &locals[hash_long(inode->i_ino ^ name, LOCAL_BITS)];
}

static bool noted(const struct local *local, const struct inode *inode, unsigned long name)
{
    return local->sb == inode->i_sb && local->inode == inode->i_ino && local->name == name;
}

static void note(const struct inode *inode, const struct qstr *name, struct sl_share_state state)
{
    unsigned long key = name_key(name);

    spin_lock(&recent);
    *slot(inode, key) = (struct local){inode->i_sb, inode->i_ino, key, jiffies, state};
    spin_unlock(&recent);
}

static bool awaits_state(const struct inode *inode)
{
    const struct local *local = slot(inode, 0);
    bool found;

    spin_lock(&recent);
    found = noted(local, inode, 0) && !local->state.changed;
    spin_unlock(&recent);
    return found;
}

static bool made_here(const struct inode *inode, const struct qstr *name, const struct sl_share_state *mac)
{
    unsigned long key = name_key(name);
    struct local *local = slot(inode, key);
    bool found;

    spin_lock(&recent);
    found = noted(local, inode, key);
    if (found && local->state.changed) {
        found = !memcmp(&local->state, mac, sizeof(*mac));
    } else if (found) {
        found = time_before(jiffies, local->when + ECHO_SECONDS * HZ);
        local->sb = NULL;
    }
    spin_unlock(&recent);
    return found;
}

static const struct path *share_with(const struct inode *inode)
{
    unsigned int index;

    for (index = 0; index < ARRAY_SIZE(roots); index++)
        if (shares[index].mnt->mnt_sb == inode->i_sb) return &shares[index];
    return NULL;
}

static void note_state(struct inode *inode)
{
    const struct path *share = share_with(inode);
    struct path path = {.dentry = d_find_any_alias(inode)};
    struct sl_share_state state = unknown;
    struct kstat stat;

    if (share) path.mnt = share->mnt;
    if (share && path.dentry && !vfs_getattr_nosec(&path, &stat, STATX_SIZE | STATX_MTIME | STATX_CTIME, 0))
        state = state_of(inode);
    note(inode, NULL, state);
    dput(path.dentry);
}

static int changed_here(struct fsnotify_group *group, u32 mask, const void *data, int data_type, struct inode *dir,
                        const struct qstr *name, u32 cookie, struct fsnotify_iter_info *info)
{
    struct inode *inode = fsnotify_data_inode(data, data_type);
    bool followed = watched(inode) || watched(dir);

    if (current == READ_ONCE(applier) || !inode) return 0;
    if (mask & (FS_DELETE | FS_MOVED_FROM)) {
        if (followed && dir) note(dir, name, unknown);
        return 0;
    }
    if (!S_ISREG(inode->i_mode)) return 0;
    if (mask & FS_CREATE) inode_has_no_xattr(inode);
    if (mask & FS_CLOSE_WRITE && !(followed && awaits_state(inode))) return 0;
    if (followed && !(mask & FS_MODIFY && inode_is_open_for_write(inode))) note_state(inode);
    else note(inode, NULL, unknown);
    return 0;
}

static void unmarked(struct fsnotify_mark *mark)
{
}

static const struct fsnotify_ops local_changes = {
    .handle_event = changed_here,
    .free_mark = unmarked,
};

static void pace(unsigned int cost)
{
    long left = window + HZ - jiffies;

    if (left > 0 && spent && spent + cost > LOOKUPS_A_SECOND) {
        schedule_timeout_killable(left);
        left = 0;
    }
    if (left <= 0) {
        window = jiffies;
        spent = 0;
    }
    spent += cost;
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

    while (*path) count += *path++ == '/';
    return count;
}

static struct inode *inode_of(struct dentry *dentry)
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

static int directory_at(const struct path *share, const char *path, struct path *found)
{
    struct dentry *directory = dget(share->dentry);
    int ret;

    while (*path) {
        size_t length = strcspn(path, "/");
        struct dentry *next = cached(directory, path, length);

        if (!next || !d_is_dir(next)) {
            dput(next);
            pace(parts(path));
            ret = vfs_path_lookup(directory, share->mnt, path, LOOKUP_DIRECTORY | LOOKUP_NO_SYMLINKS | LOOKUP_NO_XDEV, found);
            dput(directory);
            return ret;
        }
        dput(directory);
        directory = next;
        path += length + (path[length] == '/');
    }
    found->mnt = mntget(share->mnt);
    found->dentry = directory;
    return 0;
}

static const struct path *share_of(char **path)
{
    unsigned int index;

    for (index = 0; index < ARRAY_SIZE(roots); index++) {
        size_t length = strlen(roots[index] + 1);

        if (strncmp(*path, roots[index] + 1, length) || (*path)[length] != '/') continue;
        *path += length + 1;
        return &shares[index];
    }
    return NULL;
}

static bool attached(struct dentry *dentry)
{
    unsigned int renames;
    bool rooted;

    do {
        struct dentry *at = dentry;

        renames = read_seqbegin(&rename_lock);
        rcu_read_lock();
        while (!IS_ROOT(at) && !d_unhashed(at)) at = READ_ONCE(at->d_parent);
        rooted = at == at->d_sb->s_root;
        rcu_read_unlock();
    } while (read_seqretry(&rename_lock, renames));
    return rooted;
}

static struct dentry *reachable(struct inode *inode)
{
    struct dentry *alias = d_find_alias(inode);

    if (alias && attached(alias)) return alias;
    dput(alias);
    return NULL;
}

static bool stranded(struct inode *inode)
{
    struct dentry *alias;

    if (!watched(inode)) return false;
    alias = reachable(inode);
    dput(alias);
    return !alias;
}

static unsigned long path_key(const char *path)
{
    size_t length = strlen(path);

    return (unsigned long)full_name_hash(roots, path, length) << 32 | full_name_hash(NULL, path, length);
}

static void remember(unsigned int share, struct inode *inode, unsigned long key)
{
    u64 node = get_node_id(inode);

    if (node > LONG_MAX) return;
    xa_store(&remembered[share], key, xa_mk_value(node), GFP_KERNEL);
    xa_set_mark(&remembered[share], key, XA_MARK_0);
}

static int is_node(struct inode *inode, void *node)
{
    return get_node_id(inode) == *(u64 *)node;
}

static struct inode *stranded_at(unsigned int share, unsigned long key)
{
    void *entry = xa_load(&remembered[share], key);
    struct inode *inode;
    u64 node;

    if (!xa_is_value(entry)) return NULL;
    node = xa_to_value(entry);
    inode = ilookup5(shares[share].dentry->d_sb, node, is_node, &node);
    if (inode && stranded(inode)) return inode;
    iput(inode);
    return NULL;
}

static void forget_unlisted(void)
{
    unsigned int share;
    unsigned long key;
    void *entry;

    for (share = 0; share < ARRAY_SIZE(roots); share++) {
        xa_for_each(&remembered[share], key, entry) {
            struct inode *inode;

            if (xa_get_mark(&remembered[share], key, XA_MARK_0)) {
                xa_clear_mark(&remembered[share], key, XA_MARK_0);
                continue;
            }
            inode = stranded_at(share, key);
            if (!inode) xa_erase(&remembered[share], key);
            iput(inode);
        }
    }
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

static int look(struct change *change, struct dentry *from, const char *path, unsigned int cost, unsigned int flags)
{
    struct path found;
    int ret;

    pace(cost);
    ret = vfs_path_lookup(from, change->parent.mnt, path, LOOKUP_REVAL | LOOKUP_NO_XDEV | flags, &found);
    if (ret && ret != -ENOENT) return ret;
    iput(change->after);
    dput(change->entry);
    change->after = ret ? NULL : inode_of(found.dentry);
    change->entry = ret ? NULL : dget(found.dentry);
    if (!ret) path_put(&found);
    return 0;
}

static bool contradicts_mac(const struct change *change)
{
    struct inode *inode = change->after;
    bool deleted = change->intent & SL_SHARE_DELETED;

    if (deleted || !inode) return !!inode == deleted;
    return change->before == inode && (S_ISREG(inode->i_mode) || S_ISDIR(inode->i_mode)) &&
        !in_state(inode, &change->mac);
}

static bool settled(const struct change *change)
{
    struct inode *inode = change->after;
    bool deleted = change->intent & SL_SHARE_DELETED;

    if (!inode) return !change->before && (!deleted || made_here(change->directory, &change->name, &change->mac));
    if (change->before != inode) return false;
    if (deleted) return true;
    if (!S_ISREG(inode->i_mode)) return false;
    if (test_bit(FUSE_I_CHANGED_HERE, &get_fuse_inode(inode)->state)) return true;
    return inode_is_open_for_write(inode) || !in_state(inode, &change->mac) || made_here(inode, NULL, &change->mac);
}

static int refresh(struct change *change, char *path)
{
    unsigned long key = path_key(path);
    const struct path *share = clean(path) ? share_of(&path) : NULL;
    struct dentry *known;
    char *name;
    int ret;

    if (!share) return -EINVAL;
    name = strrchr(path, '/');
    if (name) *name++ = '\0';
    else name = path;
    ret = directory_at(share, name == path ? "" : path, &change->parent);
    if (ret) return ret;
    change->name = (struct qstr)QSTR_INIT(name, strlen(name));
    change->directory = inode_of(change->parent.dentry);
    if (!change->directory) return -ENOENT;
    known = cached(change->parent.dentry, name, change->name.len);
    if (known) change->before = inode_of(known);
    else if (!(change->before = stranded_at(share - shares, key)) && !watched(change->directory)) return -ENOENT;
    dput(known);
    if (change->intent & SL_SHARE_MISSED && change->before && in_state(change->before, &change->mac)) return -EALREADY;
    ret = look(change, change->parent.dentry, name, 2, 0);
    if (ret) return ret;
    if (name != path && contradicts_mac(change)) {
        name[-1] = '/';
        ret = look(change, share->dentry, path, parts(path), LOOKUP_NO_SYMLINKS);
        if (ret) return ret;
        if (change->entry) {
            dput(change->parent.dentry);
            change->parent.dentry = dget_parent(change->entry);
            iput(change->directory);
            change->directory = inode_of(change->parent.dentry);
        }
    }
    if (settled(change)) return -EALREADY;
    if (change->after && S_ISREG(change->after->i_mode)) invalidate_inode_pages2(change->after->i_mapping);
    return 0;
}

static void named(const struct change *change, u32 mask, struct inode *subject, u32 cookie)
{
    fsnotify_name(mask, subject, FSNOTIFY_EVENT_INODE, change->directory, &change->name, cookie);
}

static bool survives(struct inode *inode)
{
    const struct path *share = share_with(inode);
    char *buffer = __getname();
    struct dentry *alias;
    bool found = false;
    unsigned int tries;

    for (tries = 0; share && buffer && !found && tries < NAMES_A_FILE && (alias = reachable(inode)); tries++) {
        char *name = dentry_path_raw(alias, buffer, PATH_MAX);
        struct path path;

        dput(alias);
        if (IS_ERR(name)) break;
        if (vfs_path_lookup(share->dentry, share->mnt, name + 1, LOOKUP_REVAL | LOOKUP_NO_SYMLINKS | LOOKUP_NO_XDEV, &path)) continue;
        found = d_inode(path.dentry) == inode;
        path_put(&path);
    }
    if (buffer) __putname(buffer);
    return found;
}

static void removed(struct inode *inode)
{
    if (!S_ISDIR(inode->i_mode)) fsnotify_inode(inode, FS_ATTRIB);
    if (!survives(inode)) fsnotify_inoderemove(inode);
}

static void announce(const struct change *change)
{
    struct inode *subject = change->after ?: change->before;
    bool regular = change->after && S_ISREG(change->after->i_mode);
    u32 kind = (subject ? S_ISDIR(subject->i_mode) : change->intent & SL_SHARE_DIRECTORY) ? FS_ISDIR : 0;

    if (!change->after) {
        if (change->before) removed(change->before);
        named(change, FS_DELETE | kind, change->before ?: change->directory, 0);
        if (!(change->intent & SL_SHARE_DELETED)) note(change->directory, &change->name, unknown);
    } else if (change->before && change->before != change->after) {
        removed(change->before);
        named(change, FS_MOVED_TO | kind, change->after, fsnotify_get_cookie());
    } else if (!change->before && (!regular || change->intent & SL_SHARE_CREATED)) {
        named(change, FS_CREATE | kind, change->after, 0);
        if (regular) fsnotify_dentry(change->entry, FS_CLOSE_WRITE);
    } else {
        if (regular) {
            fsnotify_dentry(change->entry, FS_MODIFY);
            fsnotify_dentry(change->entry, FS_CLOSE_WRITE);
        }
        if (change->intent & SL_SHARE_ATTRIBUTES) fsnotify_dentry(change->entry, FS_ATTRIB);
    }
}

static unsigned int announce_all(unsigned int count)
{
    unsigned int index;

    for (index = 0; index < count; index++) {
        announce(&changes[index]);
        release(&changes[index]);
    }
    return 0;
}

static void forget_when_unused(struct super_block *sb)
{
    struct inode *inode;

    shrink_dcache_sb(sb);
    spin_lock(&sb->s_inode_list_lock);
    list_for_each_entry(inode, &sb->s_inodes, i_sb_list) d_mark_dontcache(inode);
    spin_unlock(&sb->s_inode_list_lock);
    shrink_dcache_sb(sb);
}

static ssize_t apply(struct file *file, const char __user *input, size_t size, loff_t *offset)
{
    char *records, *record, *next, *end;
    unsigned int count = 0;
    ssize_t ret;

    if (!size || size > SL_SHARE_BATCH) return -EINVAL;
    records = memdup_user_nul(input, size);
    if (IS_ERR(records)) return PTR_ERR(records);
    end = records + size;
    ret = mutex_lock_killable(&batch);
    if (ret) goto free;
    WRITE_ONCE(applier, current);
    for (record = records; record < end; record = next) {
        struct change *change = &changes[count];
        char *path = record + 1;

        next = path + strlen(path) + 1 + sizeof(change->mac);
        if (next > end) break;
        if (record[0] == (char)SL_SHARE_UNMOUNTED) {
            unsigned int index;

            for (index = 0; index < ARRAY_SIZE(roots); index++) forget_when_unused(shares[index].dentry->d_sb);
        }
        if ((record[0] & ~SL_SHARE_BITS) != SL_SHARE_INTENT) continue;
        change->intent = record[0];
        memcpy(&change->mac, next - sizeof(change->mac), sizeof(change->mac));
        if (refresh(change, path)) release(change);
        else if (++count == CHANGES_A_ROUND) count = announce_all(count);
    }
    announce_all(count);
    WRITE_ONCE(applier, NULL);
    mutex_unlock(&batch);
    ret = size;
free:
    kfree(records);
    return ret;
}

static ssize_t name_watched(struct inode *inode, unsigned int share, char *names, size_t space, char *scratch)
{
    struct dentry *alias = reachable(inode);
    char *name = alias ? dentry_path_raw(alias, scratch, PATH_MAX) : NULL;
    size_t length;

    dput(alias);
    if (IS_ERR_OR_NULL(name)) return 0;
    length = snprintf(names, space, "%s%s", roots[share] + 1, name[1] ? name : "");
    if (length >= space) return -ENOSPC;
    remember(share, inode, path_key(names));
    return length + 1;
}

static ssize_t watching(struct file *file, char __user *output, size_t size, loff_t *offset)
{
    char *names, *scratch;
    unsigned int index;
    ssize_t ret, length = 0;
    size_t used = 0;
    loff_t seen = 0;

    size = min_t(size_t, size, SL_SHARE_BATCH);
    names = kvmalloc(size + PATH_MAX, GFP_KERNEL);
    if (!names) return -ENOMEM;
    scratch = names + size;
    ret = mutex_lock_killable(&batch);
    if (ret) goto free;
    for (index = 0; index < ARRAY_SIZE(roots) && length >= 0; index++) {
        struct super_block *sb = shares[index].dentry->d_sb;
        struct inode *inode, *kept = NULL;

        spin_lock(&sb->s_inode_list_lock);
        list_for_each_entry(inode, &sb->s_inodes, i_sb_list) {
            if (!watched(inode) || seen++ < *offset || !igrab(inode)) continue;
            spin_unlock(&sb->s_inode_list_lock);
            iput(kept);
            kept = inode;
            length = name_watched(inode, index, names + used, size - used, scratch);
            if (length >= 0) used += length;
            cond_resched();
            spin_lock(&sb->s_inode_list_lock);
            if (length < 0) {
                seen--;
                break;
            }
        }
        spin_unlock(&sb->s_inode_list_lock);
        iput(kept);
    }
    if (!used) forget_unlisted();
    *offset = used ? seen : 0;
    mutex_unlock(&batch);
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
    .read = watching,
    .write = apply,
};

static struct miscdevice refresher = {
    .minor = MISC_DYNAMIC_MINOR,
    .name = "refresh",
    .fops = &operations,
    .mode = 0600,
};

static void quicken(struct super_block *sb)
{
    struct fuse_conn *connection = get_fuse_conn_super(sb);

    sb->s_bdi->ra_pages = SZ_512K >> PAGE_SHIFT;
    sb->s_flags |= SB_NOSEC;
    if (connection->no_lock) connection->no_flush = 1;
    connection->host_share = 1;
    connection->atomic_o_trunc = 0;
}

static int __init start(void)
{
    struct fsnotify_group *group = fsnotify_alloc_group(&local_changes, 0);
    unsigned int index, marked = 0;
    int ret = PTR_ERR_OR_ZERO(group);

    for (index = 0; index < ARRAY_SIZE(roots); index++) xa_init(&remembered[index]);
    for (index = 0; index < ARRAY_SIZE(roots) && !ret; index++) {
        ret = kern_path(roots[index], LOOKUP_DIRECTORY, &shares[index]);
        if (!ret && strcmp(shares[index].dentry->d_sb->s_type->name, "virtiofs")) ret = -EINVAL;
    }
    for (index = 0; index < ARRAY_SIZE(roots) && !ret; index++) {
        struct super_block *sb = shares[index].dentry->d_sb;

        quicken(sb);
        fsnotify_init_mark(&marks[index], group);
        marks[index].mask = FS_MODIFY | FS_ATTRIB | FS_CLOSE_WRITE | FS_CREATE | FS_DELETE | FS_MOVED_FROM | FS_MOVED_TO;
        ret = fsnotify_add_mark(&marks[index], sb, FSNOTIFY_OBJ_TYPE_SB, 0);
        if (ret) fsnotify_put_mark(&marks[index]);
        else marked++;
    }
    if (!ret) ret = misc_register(&refresher);
    if (!ret) return 0;
    while (marked--) {
        fsnotify_destroy_mark(&marks[marked], group);
        fsnotify_put_mark(&marks[marked]);
    }
    if (!IS_ERR(group)) {
        fsnotify_put_group(group);
        fsnotify_wait_marks_destroyed();
    }
    for (index = 0; index < ARRAY_SIZE(roots); index++) path_put(&shares[index]);
    return ret;
}
module_init(start);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Refresh shared paths after host changes and notify their watchers");
