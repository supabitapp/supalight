#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <json-c/json.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include "network.h"
#include "tasks.h"

#define IMAGES_SOCKET "/run/listeners/images.sock"

enum { MAX_ARGS = 1024, MAX_ENV = 512, MAX_BYTES = 65536, MAX_REFERENCE = 4096 };

bool hex_id(const char *value) {
    return strlen(value) == 64 && strspn(value, "0123456789abcdef") == 64;
}

static bool image_id(const char *value) {
    return !strncmp(value, "sha256:", 7) && hex_id(value + 7);
}

static int send_all(int fd, const void *data, size_t size) {
    const char *p = data;
    while (size) {
        ssize_t n = send(fd, p, size, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        size -= n;
    }
    return 0;
}

static void finish(int fd, int status, const char *error) {
    if (error) {
        uint32_t length = htonl((2u << 24) | strlen(error));
        send_all(fd, &length, sizeof(length));
        send_all(fd, error, strlen(error));
    }
    uint32_t end = htonl((3u << 24) | status);
    send_all(fd, &end, sizeof(end));
}

static int read_task(int fd, char *data, char **args) {
    uint32_t size;
    if (recv(fd, &size, sizeof(size), MSG_WAITALL) != sizeof(size)) return -1;
    size = ntohl(size);
    if (!size) return 0;
    if (size > MAX_BYTES || recv(fd, data, size, MSG_WAITALL) != size || data[size-1]) return -1;
    int count = 0;
    for (char *p = data; p < data + size; p += strlen(p) + 1) {
        if (count == MAX_ARGS) return -1;
        args[count++] = p;
    }
    args[count] = NULL;
    if (count < 3 || !*args[2] || !*args[0] || strlen(args[0]) > MAX_REFERENCE || strchr(args[0], '\n')) return -1;
    return count;
}

static int prepare(int client, const char *reference, char *id, char *message, size_t size) {
    char config[128], reply[512];
    if (image_id(reference)) {
        snprintf(config, sizeof(config), "/run/tasks/%.71s/config", reference);
        if (!access(config, R_OK)) {
            strcpy(id, reference);
            return 0;
        }
    }
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = IMAGES_SOCKET};
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct pollfd events[] = {{fd, POLLIN, 0}, {client, POLLIN, 0}};
    size_t used = 0;
    bool asked = fd >= 0 && !connect(fd, (struct sockaddr *)&address, sizeof(address)) &&
        !send_all(fd, reference, strlen(reference)) && !send_all(fd, "\n", 1);
    while (asked && used < sizeof(reply) - 1) {
        if (poll(events, 2, 30000) <= 0 || events[1].revents) {
            used = 0;
            break;
        }
        ssize_t count = read(fd, reply + used, sizeof(reply) - 1 - used);
        if (count <= 0) break;
        used += count;
    }
    if (fd >= 0) close(fd);
    reply[used] = 0;
    if (*reply == 'I' && image_id(reply + 1)) {
        strcpy(id, reply + 1);
        return 0;
    }
    snprintf(message, size, "%s\n", *reply == 'E' && reply[1] ? reply + 1 : "Cannot prepare the image. Check machine.log.");
    return -1;
}

static int control(const char *path, const char *value) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = write(fd, value, strlen(value));
    close(fd);
    return n == (ssize_t)strlen(value) ? 0 : -1;
}

static int cover(const char *source, const char *target) {
    struct stat info;
    int fd = open(target, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);
    if (fd < 0) return -1;
    bool regular = !fstat(fd, &info) && S_ISREG(info.st_mode);
    close(fd);
    return regular && !mount(source, target, NULL, MS_BIND, NULL) &&
        !mount(NULL, target, NULL, MS_REMOUNT | MS_BIND | MS_RDONLY | MS_NOSUID | MS_NODEV, NULL) ? 0 : -1;
}

static int stage(const char *image, const char *job, bool bind_hosts) {
    char lower[128], upper[128], hosts[128], options[384];
    struct stat etc;
    snprintf(lower, sizeof(lower), "/run/tasks/%s", image);
    snprintf(upper, sizeof(upper), "/run/jobs/%s/upper", job);
    snprintf(hosts, sizeof(hosts), "/run/jobs/%s/hosts", job);
    snprintf(options, sizeof(options), "lowerdir=root,upperdir=%s,workdir=/run/jobs/%s/work,userxattr", upper, job);
    if (chmod(upper, 0755) || unshare(CLONE_NEWNS) || mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) ||
        mount("/", "/tmp", NULL, MS_BIND, NULL) || mount("/proc", "/tmp/proc", NULL, MS_BIND, NULL) ||
        mount("/dev", "/tmp/dev", NULL, MS_BIND, NULL) || chdir(lower) ||
        mount("overlay", "/tmp/tmp", "overlay", MS_NOSUID | MS_NODEV, options) || chdir("/tmp/tmp")) return -1;
    if ((mkdir("proc", 0555) && errno != EEXIST) || (mkdir("dev", 0755) && errno != EEXIST) ||
        (mkdir("etc", 0755) && errno != EEXIST) || lstat("etc", &etc) || !S_ISDIR(etc.st_mode) ||
        cover("/run/tasks-resolv.conf", "etc/resolv.conf") || (bind_hosts && cover(hosts, "etc/hosts"))) return -1;
    return chdir("/tmp") || syscall(SYS_pivot_root, ".", ".") || umount2(".", MNT_DETACH) || chdir("/") ? -1 : 0;
}

static int sandbox(char **request, const char *config, const char *job, bool bind_hosts) {
    char root[128];
    snprintf(root, sizeof(root), "/run/tasks/%s/root", request[0]);
    json_object *image = json_object_from_file(config);
    json_object *env, *cwd;
    if (!image || !json_object_object_get_ex(image, "Env", &env) || !json_object_is_type(env, json_type_array) ||
        !json_object_object_get_ex(image, "WorkingDir", &cwd) || !json_object_is_type(cwd, json_type_string) ||
        json_object_array_length(env) > MAX_ENV) return 125;
    const char *directory = json_object_get_string(cwd);
    if (job && ((*directory && *directory != '/') || strlen(directory) != (size_t)json_object_get_string_len(cwd))) return 125;
    char upper[128], work[128], hosts[128];
    json_object *identity = NULL, *number;
    int64_t ids[2] = {0, 0};
    bool drop = job && json_object_object_get_ex(image, "Identity", &identity);
    if (job) {
        snprintf(upper, sizeof(upper), "/run/jobs/%s/upper", job);
        snprintf(work, sizeof(work), "/run/jobs/%s/work", job);
    }
    for (int i = 0; drop && i < 2; ++i) {
        if (!json_object_object_get_ex(identity, i ? "Gid" : "Uid", &number) ||
            !json_object_is_type(number, json_type_int)) return 125;
        ids[i] = json_object_get_int64(number);
        if (ids[i] < 0 || ids[i] > INT32_MAX || ids[i] == 65534) return 125;
    }
    if (drop && !ids[0]) return 125;
    uid_t uid = ids[0];
    gid_t gid = ids[1];
    const char *args[MAX_ARGS + MAX_ENV * 3 + 64] = {
        "bwrap", "--die-with-parent", "--new-session", "--unshare-user", "--disable-userns",
        "--unshare-pid", "--as-pid-1", "--unshare-uts", "--hostname", "task", "--unshare-ipc",
        "--unshare-cgroup", "--cap-drop", "ALL", "--clearenv", NULL
    };
    const char *mounts[] = {"--proc", "/proc", "--dev", "/dev", NULL};
    const char *resolver[] = {"--ro-bind", "/run/tasks-resolv.conf", "/etc/resolv.conf", NULL};
    const char *process[] = {"--chdir", *directory ? directory : "/", "--seccomp", "3", NULL};
    int n = 0;
    while (args[n]) ++n;
    if (drop) {
        args[n++] = "--bind";
        args[n++] = "/tmp";
        args[n++] = "/";
    } else {
        args[n++] = "--overlay-src";
        args[n++] = root;
        args[n++] = job ? "--overlay" : "--tmp-overlay";
        if (job) {
            args[n++] = upper;
            args[n++] = work;
        }
        args[n++] = "/";
    }
    if (job) {
        args[n++] = "--info-fd";
        args[n++] = "4";
        if (bind_hosts && !drop) {
            snprintf(hosts, sizeof(hosts), "/run/jobs/%s/hosts", job);
            args[n++] = "--ro-bind";
            args[n++] = hosts;
            args[n++] = "/etc/hosts";
        }
    }
    for (int i = 0; mounts[i]; i++) args[n++] = mounts[i];
    for (int i = 0; !drop && resolver[i]; i++) args[n++] = resolver[i];
    for (int i = 0; process[i]; i++) args[n++] = process[i];
    if (!strcmp(request[1], "none")) args[n++] = "--unshare-net";
    for (size_t i = 0; i < json_object_array_length(env); ++i) {
        json_object *item = json_object_array_get_idx(env, i);
        if (!json_object_is_type(item, json_type_string)) return 125;
        const char *pair = json_object_get_string(item);
        const char *sep = strchr(pair, '=');
        if (!sep || pair == sep || strlen(pair) != (size_t)json_object_get_string_len(item)) return 125;
        args[n++] = "--setenv";
        args[n++] = strndup(pair, sep - pair);
        if (!args[n-1]) return 125;
        args[n++] = sep + 1;
    }
    args[n++] = "--";
    for (int i = 2; request[i]; ++i) args[n++] = request[i];
    args[n] = NULL;
    bool shared = job && !strcmp(request[1], "inherited");
    if (setgroups(0, NULL) || (shared ? setns(4, CLONE_NEWNET) : task_network(request[1]))) {
        dprintf(2, "Cannot enter the requested network\n");
        return 125;
    }
    if (job && !strcmp(request[1], "bridge") && control("/proc/sys/net/ipv4/ip_unprivileged_port_start", "0")) {
        dprintf(2, "Cannot configure job ports\n");
        return 125;
    }
    if (job && dup2(3, 4) < 0) return 125;
    int filter = open("/etc/task.bpf", O_RDONLY);
    if (filter < 0 || dup2(filter, 3) == -1 || syscall(SYS_close_range, job ? 5 : 4, ~0U, 0)) return 125;
    if (drop && (stage(request[0], job, bind_hosts) || fchown(1, uid, -1) || fchown(2, uid, -1) ||
                 setgroups(1, &gid) || setresgid(gid, gid, gid) || setresuid(uid, uid, uid))) {
        dprintf(2, "Cannot run the job as this user\n");
        return 125;
    }
    execv("/usr/bin/bwrap", (char *const *)args);
    return 125;
}

static int supervise(int fd, int out, int err, pid_t pid) {
    int process = syscall(SYS_pidfd_open, pid, 0);
    if (process < 0) return -1;
    struct pollfd events[] = {{out, POLLIN, 0}, {err, POLLIN, 0}, {fd, POLLIN, 0}, {process, POLLIN, 0}};
    while (events[0].fd >= 0 || events[1].fd >= 0 || events[3].fd >= 0) {
        if (poll(events, 4, -1) < 0 || events[2].revents) return -1;
        if (events[3].revents) events[3].fd = -1;
        for (int i = 0; i < 2; ++i) {
            if (!events[i].revents) continue;
            struct { uint32_t header; char data[32768]; } frame;
            ssize_t count = read(events[i].fd, frame.data, sizeof(frame.data));
            if (count < 0) return -1;
            if (!count) { events[i].fd = -1; continue; }
            frame.header = htonl(((i+1) << 24) | count);
            if (send_all(fd, &frame, sizeof(frame.header) + count)) return -1;
        }
    }
    return 0;
}

static void run(int fd) {
    char data[MAX_BYTES], *args[MAX_ARGS+1];
    int count = read_task(fd, data, args);
    if (count < 0) return finish(fd, 125, "Invalid task request\n");
    if (!count) {
        if (!access("/run/docker.waiting", F_OK)) send_all(fd, "dormant", 7);
        else if (errno == ENOENT && !access("/run/docker.pid", F_OK)) send_all(fd, "docker", 6);
        return;
    }
    char id[72], config[128], message[512];
    if (prepare(fd, args[0], id, message, sizeof(message))) return finish(fd, 125, message);
    args[0] = id;
    snprintf(config, sizeof(config), "/run/tasks/%s/config", id);
    int out[2], err[2];
    if (pipe2(out, O_CLOEXEC) || pipe2(err, O_CLOEXEC)) return finish(fd, 125, "Cannot create task streams\n");
    char group[96];
    snprintf(group, sizeof(group), "/sys/fs/cgroup/supalight/%d", getpid());
    if (mkdir(group, 0700) || chdir(group)) return finish(fd, 125, "Cannot create task cgroup\n");
    pid_t parent = getpid();
    pid_t child = fork();
    if (!child) {
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) || getppid() != parent ||
            dup2(out[1], 1) < 0 || dup2(err[1], 2) < 0 || control("pids.max", "512") ||
            control("cgroup.procs", "0") || chdir("/")) _exit(125);
        _exit(sandbox(args, config, NULL, false));
    }
    close(out[1]);
    close(err[1]);
    int status = 0, result = 125;
    if (child > 0) {
        if (supervise(fd, out[0], err[0], child)) {
            kill(child, SIGKILL);
            control("cgroup.kill", "1");
        }
        if (waitpid(child, &status, 0) == child)
            result = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    }
    if (chdir("/")) perror("leave task cgroup directory");
    for (unsigned i = 0; rmdir(group); ++i) {
        if (errno != EBUSY || i == 100) return finish(fd, 125, "Task cgroup still busy\n");
        usleep(1000);
    }
    finish(fd, result, NULL);
}

static int listen_tasks(unsigned port, const char *ready) {
    int listener = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_vm address = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = port};
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) ||
        listen(listener, 256) || mkdir(ready, 0700)) {
        perror("task listener");
        return -1;
    }
    return listener;
}

static int jobs(void) {
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = SL_JOBS_SOCKET};
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    mode_t mask = umask(0177);
    int bound = fd >= 0 && !bind(fd, (struct sockaddr *)&address, sizeof(address));
    umask(mask);
    if (!bound || listen(fd, 256) || mkdir("/run/listeners/jobs", 0700)) {
        perror("jobs listener");
        return 1;
    }
    struct pollfd ready = {fd, POLLIN, 0};
    while (poll(&ready, 1, -1) < 0) {
        if (errno != EINTR) return 1;
    }
    if (!(ready.revents & POLLIN) || dup2(fd, STDIN_FILENO) < 0) return 1;
    if (fd != STDIN_FILENO) close(fd);
    execl("/sbin/jobs", "jobs", NULL);
    perror("start jobs");
    return 1;
}

static int images(void) {
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = IMAGES_SOCKET};
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    mode_t mask = umask(0177);
    int bound = fd >= 0 && !bind(fd, (struct sockaddr *)&address, sizeof(address));
    umask(mask);
    if (!bound || listen(fd, 256) || mkdir("/run/listeners/images", 0700)) {
        perror("image listener");
        return 1;
    }
    struct pollfd ready = {fd, POLLIN, 0};
    while (poll(&ready, 1, -1) < 0) {
        if (errno != EINTR) return 1;
    }
    if (!(ready.revents & POLLIN) || dup2(fd, STDIN_FILENO) < 0) return 1;
    if (fd != STDIN_FILENO) close(fd);
    execl("/sbin/jobs", "jobs", "images", NULL);
    perror("start image service");
    return 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "jobs")) return jobs();
    if (argc == 2 && !strcmp(argv[1], "images")) return images();
    if (argc != 1) {
        bool custom = argc > 1 && !strcmp(argv[1], "--job-config");
        if (custom) { ++argv; --argc; }
        bool bind_hosts = argc > 1 && !strcmp(argv[1], "--job-hosts");
        if (bind_hosts) { ++argv; --argc; }
        if (argc < 5 || argc > MAX_ARGS + 2 || !hex_id(argv[1]) ||
            strncmp(argv[2], "sha256:", 7) || !hex_id(argv[2] + 7)) return 125;
        char config[128];
        if (custom) snprintf(config, sizeof(config), "/run/jobs/%s/config", argv[1]);
        else snprintf(config, sizeof(config), "/run/tasks/%s/config", argv[2]);
        if (signal(SIGINT, SIG_DFL) == SIG_ERR) return 125;
        return sandbox(argv + 2, config, argv[1], bind_hosts);
    }
    int listener = listen_tasks(2379, "/run/listeners/tasks");
    if (listener < 0) return 1;
    signal(SIGCHLD, SIG_IGN);
    pid_t parent = getpid();
    for (;;) {
        struct sockaddr_vm peer;
        socklen_t size = sizeof(peer);
        int fd = accept4(listener, (struct sockaddr *)&peer, &size, SOCK_CLOEXEC);
        if (fd < 0) {
            if (errno == EINTR) continue;
            perror("task accept");
            return 1;
        }
        if (peer.svm_cid == VMADDR_CID_HOST && !fork()) {
            if (prctl(PR_SET_PDEATHSIG, SIGKILL) || getppid() != parent) _exit(1);
            signal(SIGCHLD, SIG_DFL);
            close(listener);
            run(fd);
            _exit(0);
        }
        close(fd);
    }
}
