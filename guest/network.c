#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <event2/listener.h>
#include <event2/event.h>
#include <fcntl.h>
#include <json-c/json.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include "network.h"
#include "stream.h"

static const struct sockaddr_un engine = {.sun_family = AF_UNIX, .sun_path = "/run/docker.sock"};

struct supervisor {
    struct event_base *loop;
    pid_t daemon;
    int running;
    int owner;
};

static void control(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    (void)listener;
    if (size == sizeof(struct sockaddr_vm) && ((struct sockaddr_vm *)addr)->svm_cid == VMADDR_CID_HOST) {
        if (ctx) {
            struct supervisor *s = ctx;
            s->owner = fd;
            event_base_loopbreak(s->loop);
            return;
        } else if (!fork()) {
            if (dup2(fd, STDOUT_FILENO) < 0 || syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
            execl("/sbin/idle", "idle", NULL);
            _exit(1);
        }
    }
    close(fd);
}

static int bind_service(struct event_base *loop, unsigned port, evconnlistener_cb accept, void *context) {
    struct sockaddr_vm local = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = port};
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    return fd >= 0 && !bind(fd, (struct sockaddr *)&local, sizeof(local)) &&
        evconnlistener_new(loop, accept, context, LEV_OPT_CLOSE_ON_EXEC, 256, fd);
}

struct engine_stream {
    sl_Stream stream;
    struct event *events[SL_EVENTS];
    unsigned enabled;
    const struct sockaddr_un *target;
};

static void close_engine(struct engine_stream *client) {
    for (unsigned i = 0; i < SL_EVENTS; ++i)
        if (client->events[i]) event_free(client->events[i]);
    close(client->stream.wire);
    if (client->stream.local >= 0) close(client->stream.local);
    free(client);
}

static void engine_update(int fd, short flags, void *context) {
    (void)fd;
    (void)flags;
    struct engine_stream *client = context;
    sl_Stream *s = &client->stream;
    if (client->target) {
        int64_t n = sl_receive(s);
        if (n == SL_IO_AGAIN || n == SL_IO_INTERRUPTED) return;
        if (n <= 0 || s->wire_eof || s->got_fin) return close_engine(client);
        if (!s->buffered) return;
        if (connect(s->local, (const struct sockaddr *)client->target, sizeof(*client->target))) return close_engine(client);
        client->target = NULL;
    }
    unsigned next = sl_pump(s);
    if (!next) return close_engine(client);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        unsigned bit = 1 << i;
        if (!((client->enabled ^ next) & bit)) continue;
        if (next & bit) {
            if (event_add(client->events[i], NULL)) return close_engine(client);
        } else event_del(client->events[i]);
    }
    client->enabled = next;
}

static void accept_engine(struct evconnlistener *listener, int fd, struct sockaddr *addr, int size, void *ctx) {
    if (size != sizeof(struct sockaddr_vm) || ((struct sockaddr_vm *)addr)->svm_cid != VMADDR_CID_HOST) {
        close(fd);
        return;
    }
    struct engine_stream *client = calloc(1, sizeof(*client));
    if (!client) { close(fd); return; }
    struct event_base *loop = evconnlistener_get_base(listener);
    client->target = ctx;
    client->stream.wire = fd;
    client->stream.local = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (client->stream.local < 0) return close_engine(client);
    for (unsigned i = 0; i < SL_EVENTS; ++i) {
        int target = i < SL_LOCAL_READ ? fd : client->stream.local;
        short mask = i % 2 ? EV_WRITE : EV_READ;
        client->events[i] = event_new(loop, target, mask | EV_PERSIST, engine_update, client);
        if (!client->events[i]) return close_engine(client);
    }
    client->enabled = 1 << SL_WIRE_READ;
    if (event_add(client->events[SL_WIRE_READ], NULL)) close_engine(client);
}

static void reap(int sig, short events, void *ctx) {
    (void)sig;
    (void)events;
    struct supervisor *s = ctx;
    pid_t pid;
    while ((pid = waitpid(-1, NULL, WNOHANG)) > 0) {
        if (pid != s->daemon) continue;
        s->daemon = 0;
        s->running = 0;
        event_base_loopbreak(s->loop);
        return;
    }
}

static int64_t stop_timeout(const char *id, json_object *grants) {
    json_object *value;
    if (grants && json_object_object_get_ex(grants, id, &value)) return json_object_get_int64(value);
    char path[128];
    snprintf(path, sizeof(path), "/var/lib/docker/containers/%.64s/config.v2.json", id);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) return 0;
    json_object *data = json_object_from_fd(fd), *config;
    close(fd);
    int64_t seconds = 0;
    if (data && json_object_object_get_ex(data, "Config", &config) &&
        json_object_object_get_ex(config, "StopTimeout", &value) && json_object_is_type(value, json_type_int)) {
        seconds = json_object_get_int64(value);
        if (grants && json_object_object_add(grants, id, json_object_get(value))) json_object_put(value);
    }
    json_object_put(data);
    return seconds;
}

static int64_t container_stop_timeout(json_object *grants) {
    const char *root = "/run/docker/containerd/daemon/io.containerd.runtime.v2.task/moby";
    DIR *tasks = opendir(root);
    if (!tasks) return 0;
    int64_t longest = 0;
    struct dirent *entry;
    while ((entry = readdir(tasks))) {
        const char *id = entry->d_name;
        if (strlen(id) != 64 || strspn(id, "0123456789abcdef") != 64) continue;
        char path[160];
        snprintf(path, sizeof(path), "%s/%.64s/init.pid", root, id);
        FILE *file = fopen(path, "re");
        if (!file) continue;
        int pid;
        int parsed = fscanf(file, "%d", &pid);
        fclose(file);
        if (parsed != 1 || pid < 2 || kill(pid, 0)) continue;
        int64_t seconds = stop_timeout(id, grants);
        if (seconds < 0 || (longest >= 0 && seconds > longest)) longest = seconds;
    }
    closedir(tasks);
    return longest;
}

static int wait_engine(const struct supervisor *s, int fd, int gate, json_object *grants) {
    struct pollfd events[] = {{.fd = fd, .events = POLLIN}, {.fd = gate, .events = POLLIN},
                              {.fd = s->owner, .events = POLLIN}};
    int seconds = s->running ? 20 : 2;
    int64_t elapsed = 0, limit = 0;
    for (;;) {
        int rc = poll(events, elapsed ? 3 : 1, seconds * 1000);
        if (rc < 0 || events[0].revents) return rc > 0 && (events[0].revents & POLLIN);
        if (events[1].revents) return 0;
        if (events[2].revents) {
            char request;
            ssize_t count = read(events[2].fd, &request, 1);
            if (count < 0 && (errno == EAGAIN || errno == EINTR)) continue;
            if (count == 1 && request == 'F') {
                if (write(gate, "force\n", 6) != 6) return 0;
                return poll(events, 2, 20000) > 0 && (events[0].revents & POLLIN);
            }
            fprintf(stderr, "Shutdown control unavailable\n");
            events[2].fd = -1;
            continue;
        }
        if (!s->running || gate < 0) return 0;
        siginfo_t stopped = {0};
        if (waitid(P_PID, s->daemon, &stopped, WSTOPPED | WNOHANG | WNOWAIT) || stopped.si_pid) return 0;
        elapsed += seconds;
        if (limit <= 0 || limit > elapsed) {
            int64_t next = container_stop_timeout(grants);
            if (limit && next >= 0 && next < elapsed) next = elapsed;
            limit = next;
        }
        if (limit >= 0) {
            int64_t left = limit - (elapsed - 5);
            if (left <= 0) return 0;
            if (left < seconds) seconds = (int)left;
        }
    }
}

static int stop_engine(const struct supervisor *s, int gate) {
    if (s->daemon <= 0) return 0;
    struct pollfd p = {.fd = syscall(SYS_pidfd_open, s->daemon, 0), .events = POLLIN};
    if (p.fd < 0 || poll(&p, 1, 0) || syscall(SYS_pidfd_send_signal, p.fd, SIGTERM, NULL, 0)) return 0;
    json_object *grants = json_object_new_object();
    int stopped = wait_engine(s, p.fd, gate, grants);
    json_object_put(grants);
    if (!stopped) {
        fprintf(stderr, "Docker did not stop after TERM\n");
        syscall(SYS_pidfd_send_signal, p.fd, SIGKILL, NULL, 0);
        return 0;
    }
    int status;
    return waitpid(s->daemon, &status, 0) == s->daemon && s->running &&
        WIFEXITED(status) && !WEXITSTATUS(status);
}

static int finish(struct supervisor *s) {
    if (!s->running) fprintf(stderr, "Docker engine or relay stopped unexpectedly\n");
    signal(SIGCHLD, SIG_DFL);
    if (s->owner >= 0) s->owner = dup2(s->owner, STDIN_FILENO);
    syscall(SYS_close_range, 3, ~0U, 0);
    int pair[2];
    pid_t child = -1;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) goto emergency;
    child = fork();
    if (!child) {
        if (dup2(pair[1], STDIN_FILENO) < 0 || syscall(SYS_close_range, 3, ~0U, 0)) _exit(1);
        execl("/sbin/shutdown", "shutdown", s->running ? "running" : "failed", NULL);
        _exit(1);
    }
    close(pair[1]);
    if (child < 0) goto emergency;
    int group = open("/sys/fs/cgroup/cgroup.procs", O_WRONLY | O_CLOEXEC);
    if (group < 0 || write(group, "0", 1) != 1) goto emergency;
    close(group);
    struct pollfd gate = {.fd = pair[0], .events = POLLIN};
    char stop;
    if (poll(&gate, 1, 25000) <= 0 || read(pair[0], &stop, 1) != 1 || stop != 'S') goto emergency;
    int clean = stop_engine(s, pair[0]);
    s->daemon = 0;
    if (write(pair[0], clean ? "1\n" : "0\n", 2) == 2) poll(&gate, 1, 25000);
emergency:
    fprintf(stderr, "Guest cleanup failed, forcing power off\n");
    if (child > 0) kill(child, SIGKILL);
    if (s->daemon > 0) stop_engine(s, -1);
    sync();
    execl("/sbin/poweroff", "poweroff", "-f", NULL);
    return 1;
}

static int relay(const char *daemon, int aborting) {
    struct supervisor s = {.loop = event_base_new(), .daemon = atoi(daemon), .owner = -1};
    struct event *children = s.loop ? evsignal_new(s.loop, SIGCHLD, reap, &s) : NULL;
    siginfo_t info = {0};
    if (s.daemon <= 0 || waitid(P_PID, s.daemon, &info, WEXITED | WNOHANG | WNOWAIT) || info.si_pid) s.daemon = 0;
    s.running = !aborting && s.daemon && children && !event_add(children, NULL) &&
        bind_service(s.loop, 2376, control, &s) && bind_service(s.loop, 2377, control, NULL) &&
        bind_service(s.loop, 2375, accept_engine, (void *)&engine);
    if (s.running && event_base_dispatch(s.loop)) s.running = 0;
    return finish(&s);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc == 3 && !strcmp(argv[1], "relay")) return relay(argv[2], 0);
    return argc == 3 && !strcmp(argv[1], "abort") ? relay(argv[2], 1) : 2;
}
