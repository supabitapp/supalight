#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static inline uint64_t ticks(void) {
    uint64_t value;
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(value));
    return value;
}

static uint64_t frequency(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(value));
    return value;
}

static void fail(const char *what) {
    perror(what);
    exit(1);
}

static void stamps(const char *mode, const char *path, int count) {
    uint64_t *before = malloc(count * sizeof(uint64_t)), *after = malloc(count * sizeof(uint64_t));
    char block[4096];
    struct statx attributes;
    int fd = open(path, O_RDWR | O_CREAT, 0644);
    if (fd < 0) fail(path);
    memset(block, 7, sizeof(block));
    if (pwrite(fd, block, sizeof(block), 0) != sizeof(block)) fail("write");
    for (int i = 0; i < count; i++) {
        before[i] = ticks();
        if (!strcmp(mode, "stat")) {
            if (statx(fd, "", AT_EMPTY_PATH | AT_STATX_FORCE_SYNC, STATX_BASIC_STATS, &attributes)) fail("statx");
        } else if (!strcmp(mode, "fsync")) {
            if (fsync(fd)) fail("fsync");
        } else {
            if (getppid() < 0) fail("getppid");
        }
        after[i] = ticks();
    }
    printf("frequency %llu\n", (unsigned long long)frequency());
    for (int i = 0; i < count; i++) printf("%llu %llu\n", (unsigned long long)before[i], (unsigned long long)after[i]);
}

static double milliseconds(uint64_t start) { return (double)(ticks() - start) * 1000 / frequency(); }

static void files(const char *folder, int count, int size, int rounds) {
    char path[4096], *block = malloc(size), *data = malloc(size + 1);
    memset(block, 7, size);
    for (int round = 0; round < rounds; round++) {
        uint64_t start = ticks();
        for (int i = 0; i < count; i++) {
            snprintf(path, sizeof(path), "%s/%d", folder, i);
            int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
            if (fd < 0) fail(path);
            if (write(fd, block, size) != size) fail("write");
            close(fd);
        }
        double wrote = milliseconds(start);
        start = ticks();
        for (int i = 0; i < count; i++) {
            struct stat attributes;
            snprintf(path, sizeof(path), "%s/%d", folder, i);
            int fd = open(path, O_RDONLY | O_CLOEXEC);
            if (fd < 0) fail(path);
            if (fstat(fd, &attributes)) fail("fstat");
            if (read(fd, data, size + 1) != size || read(fd, data, 1) != 0) fail("read");
            close(fd);
        }
        double read_back = milliseconds(start);
        start = ticks();
        for (int i = 0; i < count; i++) {
            snprintf(path, sizeof(path), "%s/%d", folder, i);
            if (unlink(path)) fail("unlink");
        }
        printf("write %.3f read %.3f unlink %.3f\n", wrote, read_back, milliseconds(start));
    }
}

int main(int argc, char **argv) {
    if (argc == 4) stamps(argv[1], argv[2], atoi(argv[3]));
    else if (argc == 6 && !strcmp(argv[1], "files")) files(argv[2], atoi(argv[3]), atoi(argv[4]), atoi(argv[5]));
    else return 2;
    return 0;
}
