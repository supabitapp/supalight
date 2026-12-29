#include <linux/bio.h>
#include <linux/blkdev.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/module.h>
#include <linux/virtio.h>
#include <linux/virtio_config.h>
#include "swap.h"

struct chunk {
    __le32 index;
    u8 mapped;
    struct bio *discard;
};

struct store {
    struct virtqueue *queue;
    struct gendisk *disk;
    u64 size;
    void *memory;
    spinlock_t lock;
    struct chunk chunks[];
};

static void released(struct virtqueue *queue)
{
    struct store *store = queue->vdev->priv;
    struct chunk *chunk;
    unsigned long flags;
    unsigned int length;

    spin_lock_irqsave(&store->lock, flags);
    while ((chunk = virtqueue_get_buf(queue, &length))) {
        struct bio *bio = chunk->discard;
        bool mapped = length == 1 && chunk->mapped == 1;
        chunk->mapped = mapped;
        chunk->discard = NULL;
        spin_unlock_irqrestore(&store->lock, flags);
        if (mapped) bio_endio(bio);
        else bio_io_error(bio);
        spin_lock_irqsave(&store->lock, flags);
    }
    spin_unlock_irqrestore(&store->lock, flags);
}

static void discard(struct store *store, struct bio *bio, u64 offset)
{
    struct chunk *chunk = &store->chunks[offset / SL_SWAP_CHUNK];
    struct scatterlist index, status;
    struct scatterlist *buffers[] = { &index, &status };
    unsigned long flags;

    if (offset % SL_SWAP_CHUNK || bio->bi_iter.bi_size != SL_SWAP_CHUNK)
        return bio_endio(bio);
    sg_init_one(&index, &chunk->index, sizeof(chunk->index));
    sg_init_one(&status, &chunk->mapped, sizeof(chunk->mapped));
    spin_lock_irqsave(&store->lock, flags);
    if (chunk->discard || !chunk->mapped ||
        virtqueue_add_sgs(store->queue, buffers, 1, 1, chunk, GFP_ATOMIC)) {
        spin_unlock_irqrestore(&store->lock, flags);
        return bio_io_error(bio);
    }
    chunk->discard = bio;
    virtqueue_kick(store->queue);
    spin_unlock_irqrestore(&store->lock, flags);
}

static void transfer(struct bio *bio)
{
    struct store *store = bio->bi_bdev->bd_disk->private_data;
    u64 offset = (u64)bio->bi_iter.bi_sector << SECTOR_SHIFT;
    struct bio_vec vec;
    struct bvec_iter iter;
    unsigned long flags;

    if (offset > store->size || bio->bi_iter.bi_size > store->size - offset)
        return bio_io_error(bio);
    if (bio_op(bio) == REQ_OP_DISCARD)
        return discard(store, bio, offset);
    if (bio_op(bio) != REQ_OP_READ && bio_op(bio) != REQ_OP_WRITE)
        return bio_io_error(bio);
    bio_for_each_segment(vec, bio, iter) {
        void *page;
        struct chunk *chunk = &store->chunks[offset / SL_SWAP_CHUNK];
        spin_lock_irqsave(&store->lock, flags);
        if (chunk->discard || !chunk->mapped ||
            vec.bv_len > SL_SWAP_CHUNK - offset % SL_SWAP_CHUNK) {
            spin_unlock_irqrestore(&store->lock, flags);
            return bio_io_error(bio);
        }
        page = bvec_kmap_local(&vec);
        if (bio_op(bio) == REQ_OP_WRITE)
            memcpy(store->memory + offset, page, vec.bv_len);
        else
            memcpy(page, store->memory + offset, vec.bv_len);
        kunmap_local(page);
        spin_unlock_irqrestore(&store->lock, flags);
        offset += vec.bv_len;
    }
    bio_endio(bio);
}

static const struct block_device_operations operations = {
    .owner = THIS_MODULE,
    .submit_bio = transfer,
};

static int attach(struct virtio_device *dev)
{
    struct queue_limits limits = {
        .logical_block_size = PAGE_SIZE,
        .physical_block_size = PAGE_SIZE,
        .max_hw_discard_sectors = SL_SWAP_CHUNK >> SECTOR_SHIFT,
        .max_discard_segments = 1,
        .discard_granularity = SL_SWAP_CHUNK,
        .features = BLK_FEAT_SYNCHRONOUS,
    };
    struct virtio_shm_region region;
    struct store *store;
    struct gendisk *disk;
    unsigned int count;
    u8 ready;
    int ret;

    if (!virtio_get_shm_region(dev, &region, 0) || !region.len ||
        region.len % SL_SWAP_CHUNK || region.len / SL_SWAP_CHUNK > SL_SWAP_MAX_CHUNKS)
        return -EINVAL;
    count = region.len / SL_SWAP_CHUNK;
    store = devm_kzalloc(&dev->dev, struct_size(store, chunks, count), GFP_KERNEL);
    if (!store) return -ENOMEM;
    spin_lock_init(&store->lock);
    store->size = region.len;
    for (unsigned int i = 0; i < count; i++) {
        store->chunks[i].index = cpu_to_le32(i);
        store->chunks[i].mapped = 1;
    }
    store->memory = devm_memremap(&dev->dev, region.addr, region.len, MEMREMAP_WB);
    if (IS_ERR(store->memory)) return PTR_ERR(store->memory);
    dev->priv = store;
    store->queue = virtio_find_single_vq(dev, released, "discard");
    if (IS_ERR(store->queue)) return PTR_ERR(store->queue);
    virtio_device_ready(dev);
    ret = read_poll_timeout(virtio_cread8, ready, ready, 1000, 10000000, false, dev, 0);
    if (ret) goto reset;

    disk = blk_alloc_disk(&limits, NUMA_NO_NODE);
    if (IS_ERR(disk)) {
        ret = PTR_ERR(disk);
        goto reset;
    }
    store->disk = disk;
    disk->private_data = store;
    disk->fops = &operations;
    disk->flags |= GENHD_FL_NO_PART;
    strscpy(disk->disk_name, "slmem", DISK_NAME_LEN);
    set_capacity(disk, region.len >> SECTOR_SHIFT);
    ret = device_add_disk(&dev->dev, disk, NULL);
    if (!ret) return 0;
    put_disk(disk);
reset:
    virtio_reset_device(dev);
    dev->config->del_vqs(dev);
    return ret;
}

static void detach(struct virtio_device *dev)
{
    struct store *store = dev->priv;
    del_gendisk(store->disk);
    put_disk(store->disk);
    virtio_reset_device(dev);
    dev->config->del_vqs(dev);
}

static const struct virtio_device_id ids[] = { { SL_SWAP_DEVICE, VIRTIO_DEV_ANY_ID }, { 0 } };
static struct virtio_driver slmem_driver = {
    .driver.name = "slmem",
    .driver.suppress_bind_attrs = true,
    .id_table = ids,
    .probe = attach,
    .remove = detach,
};
module_virtio_driver(slmem_driver);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Volatile swap backed by shared memory");
