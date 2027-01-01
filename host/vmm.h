#pragma once
#include <stdbool.h>
#include <stdint.h>

struct sl_vmm_disk {
    const char *path;
    bool writable;
    bool full_sync;
};

struct sl_vmm_share {
    const char *tag;
    const char *path;
};

struct sl_vmm {
    uint32_t cpus;
    uint64_t memory;
    const char *kernel;
    const char *command_line;
    const char *folder;
    const struct sl_vmm_disk *disks;
    uint32_t disk_count;
    const struct sl_vmm_share *shares;
    uint32_t share_count;
    uint8_t mac[6];
    int network;
    int console;
    uint32_t listen_port;
    void *context;
    void (*arrived)(void *context, int fd);
    void (*stopped)(void *context, int status);
};

/* A backend that exports `sl_vmm_owns_network` talks to vmnet itself and gets -1 as `network`. */
typedef int (*sl_vmm_start_fn)(const struct sl_vmm *vmm);
typedef int (*sl_vmm_dial_fn)(uint32_t port);
