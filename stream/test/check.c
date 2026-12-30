#include "../stream.h"
#include "env.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

enum { WIRE = 3, LOCAL = 4, GRANT = 16384, WINDOW = 4 * GRANT, DATA = 0x8000, STOP = 0xfffe, ACK = 0xffff };
enum { READ, WRITE, SHUT };
enum { UNLIMITED = SIZE_MAX };
#ifdef __APPLE__
enum { STOP_SHUTDOWNS = 0 };
#else
enum { STOP_SHUTDOWNS = 1 };
#endif

struct end {
    size_t readable, writable;
    int read_fault, write_fault;
    bool eof;
    unsigned shut[2];
    uint8_t sent[4096];
    size_t sent_size;
};

struct peer {
    uint8_t header[2];
    size_t header_size, payload, credit, unacked;
    bool stopped, finished, sent_stop, sent_fin;
};

struct env {
    uint8_t *state;
    uint64_t random, log;
    size_t calls, stalls;
    int failure;
    bool ragged;
    uint32_t seed;
    struct end ends[2];
    struct peer peer;
    size_t head, queued, pending, outbound, inbound, delivered, forwarded;
    uint8_t queue[1 << 19];
};

struct engine {
    const char *name;
    long (*receive)(void *state);
    bool traps;
};

struct run {
    const struct engine *engine;
    sl_Stream state;
    struct env env;
};

static struct env *env;
static int trapped;

static void die(const char *message) {
    printf("FAIL %s\n", message);
    exit(2);
}

static void note(uint64_t value) {
    env->log = (env->log ^ value) * 0x100000001b3ull;
}

static uint64_t roll(uint64_t *random, uint64_t bound) {
    *random ^= *random << 13;
    *random ^= *random >> 7;
    *random ^= *random << 17;
    return *random % bound;
}

static uint8_t pattern(uint32_t seed, size_t at) {
    return (uint8_t)(((uint32_t)at ^ seed) * 0x9e3779b1u >> 24);
}

static struct end *enter(int operation, int fd, const void *data, size_t size) {
    if (fd != WIRE && fd != LOCAL) die("unknown descriptor");
    size_t offset = (const uint8_t *)data - env->state;
    if (offset > sizeof(sl_Stream) || size > sizeof(sl_Stream) - offset) die("buffer outside the caller-owned state");
    env->calls++;
    note(operation);
    note(fd);
    note(offset);
    note(size);
    return &env->ends[fd - WIRE];
}

static ssize_t fail(int error) {
    errno = error;
    env->failure = error == EAGAIN ? SL_IO_AGAIN : error == EINTR ? SL_IO_INTERRUPTED :
        error == ECONNRESET ? SL_IO_RESET : error == EPIPE ? SL_IO_PIPE : SL_IO_FAILED;
    env->stalls += error == EAGAIN;
    note(env->failure);
    return -1;
}

static size_t portion(size_t size, size_t *budget) {
    if (size > *budget) size = *budget;
    if (size > 1 && env->ragged && !roll(&env->random, 4)) size = 1 + roll(&env->random, size);
    if (*budget != UNLIMITED) *budget -= size;
    return size;
}

static void absorb(uint8_t byte) {
    struct peer *peer = &env->peer;
    if (peer->payload) {
        if (byte != pattern(env->seed, env->forwarded++)) die("corrupt outbound payload");
        peer->payload--;
        peer->unacked++;
        return;
    }
    peer->header[peer->header_size++] = byte;
    if (peer->header_size < sizeof(peer->header)) return;
    peer->header_size = 0;
    unsigned frame = peer->header[0] << 8 | peer->header[1];
    if (frame == ACK) peer->credit += GRANT;
    else if (frame == STOP) peer->stopped = true;
    else if (frame == DATA) peer->finished = true;
    else if (frame > DATA && frame <= DATA + GRANT) peer->payload = frame - DATA;
    else die("malformed frame on the wire");
}

ssize_t env_read(int fd, void *data, size_t size) {
    struct end *end = enter(READ, fd, data, size);
    if (end->read_fault) {
        int error = end->read_fault;
        end->read_fault = 0;
        return fail(error);
    }
    if (env->ragged && !roll(&env->random, 16)) return fail(EINTR);
    size_t ready = fd == WIRE ? env->queued - env->head : env->pending;
    if (!ready && end->eof) {
        note(0);
        return 0;
    }
    size_t count = portion(size < ready ? size : ready, &end->readable);
    if (!count) return fail(EAGAIN);
    uint8_t *bytes = data;
    for (size_t i = 0; i < count; ++i) {
        bytes[i] = fd == WIRE ? env->queue[env->head++] : pattern(env->seed, env->outbound++);
        note(bytes[i]);
    }
    if (fd == LOCAL) env->pending -= count;
    return count;
}

ssize_t env_write(int fd, const void *data, size_t size) {
    struct end *end = enter(WRITE, fd, data, size);
    if (end->write_fault) {
        int error = end->write_fault;
        end->write_fault = 0;
        return fail(error);
    }
    if (env->ragged && !roll(&env->random, 16)) return fail(EINTR);
    size_t count = portion(size, &end->writable);
    if (!count) return fail(EAGAIN);
    const uint8_t *bytes = data;
    for (size_t i = 0; i < count; ++i) {
        note(bytes[i]);
        if (end->sent_size < sizeof(end->sent)) end->sent[end->sent_size++] = bytes[i];
        if (fd == WIRE) absorb(bytes[i]);
        else if (bytes[i] != pattern(~env->seed, env->delivered++)) die("corrupt inbound payload");
    }
    return count;
}

int env_shutdown(int fd, int how) {
    struct end *end = enter(SHUT, fd, env->state, 0);
    note(how);
    end->shut[how == SHUT_WR]++;
    return 0;
}

static void push(uint8_t byte) {
    if (env->head == env->queued) env->head = env->queued = 0;
    if (env->queued == sizeof(env->queue)) die("wire queue overflow");
    env->queue[env->queued++] = byte;
}

static void emit(unsigned frame) {
    push(frame >> 8);
    push(frame & 255);
}

static void payload(size_t length) {
    for (size_t i = 0; i < length; ++i) push(pattern(~env->seed, env->inbound++));
}

static void data(size_t length) {
    emit(DATA + length);
    payload(length);
}

static long blood_receive(void *state) {
    long count = sl_receive(state);
    trapped = blood_last_trap_code();
    return count;
}

static long old_receive(void *state) {
    long count = reference_receive(state);
    trapped = 0;
    return count < 0 ? env->failure : count;
}

static const struct engine engines[] = {
    {"reference", old_receive, false},
    {"blood", blood_receive, true},
};
static struct run runs[2];
static const char *fixture;
static unsigned failures, checks;

#define EXPECT(condition) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        printf("FAIL %s on %s: %s (line %d)\n", fixture, run->engine->name, #condition, __LINE__); \
    } \
} while (0)

static sl_Stream *fresh(struct run *run, uint32_t seed) {
    memset(&run->state, 0, sizeof(run->state));
    memset(&run->env, 0, offsetof(struct env, queue));
    run->state.wire = WIRE;
    run->state.local = LOCAL;
    env = &run->env;
    env->state = (uint8_t *)&run->state;
    env->seed = seed;
    env->random = seed * 0x9e3779b97f4a7c15ull + 1;
    env->peer.credit = WINDOW;
    for (int i = 0; i < 2; ++i) env->ends[i].readable = env->ends[i].writable = UNLIMITED;
    return &run->state;
}

static long receive(struct run *run) {
    env = &run->env;
    long count = run->engine->receive(&run->state);
    EXPECT(!trapped);
    return count;
}

static void fragmented(struct run *run) {
    sl_Stream *s = fresh(run, 1);
    data(5);
    env->ends[0].readable = 1;
    EXPECT(receive(run) == 1 && s->header == 1 && !s->remaining);
    env->ends[0].readable = 1;
    EXPECT(receive(run) == 1 && !s->header && s->remaining == 5);
    env->ends[0].readable = 2;
    EXPECT(receive(run) == 2 && s->buffered == 2 && s->remaining == 3);
    EXPECT(receive(run) == SL_IO_AGAIN && s->buffered == 2);
    env->ends[0].readable = 3;
    EXPECT(receive(run) == 3 && s->buffered == 5 && !s->remaining);
    for (size_t i = 0; i < 5; ++i) EXPECT(s->input[i] == pattern(~1u, i));
    EXPECT(receive(run) == SL_IO_AGAIN);

    s = fresh(run, 2);
    s->head = WINDOW - 100;
    data(GRANT);
    EXPECT(receive(run) == 2);
    EXPECT(receive(run) == 100 && s->remaining == GRANT - 100);
    EXPECT(receive(run) == GRANT - 100 && s->buffered == GRANT);
    EXPECT(s->input[WINDOW - 1] == pattern(~2u, 99) && s->input[0] == pattern(~2u, 100));
}

static void malformed(struct run *run) {
    static const struct { unsigned frame; size_t outstanding; bool got_stop, got_fin; } cases[] = {
        {0x0000, 0, false, false}, {0x0001, WINDOW, false, false}, {0x7fff, WINDOW, false, false},
        {0xfffd, WINDOW, false, false}, {ACK, 0, false, false}, {ACK, GRANT - 1, false, false},
        {STOP, 0, false, false}, {STOP, GRANT, true, false}, {DATA, 0, false, true}, {DATA + 1, 0, false, true},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); ++i) {
        sl_Stream *s = fresh(run, 3);
        s->outstanding = cases[i].outstanding;
        s->got_stop = cases[i].got_stop;
        s->got_fin = cases[i].got_fin;
        emit(cases[i].frame);
        EXPECT(receive(run) == 0);
        EXPECT(s->outstanding == cases[i].outstanding && s->got_stop == cases[i].got_stop && !s->remaining);
        EXPECT(!s->buffered && !env->ends[1].shut[0]);
    }
}

static void end_of_input(struct run *run) {
    sl_Stream *s = fresh(run, 4);
    env->ends[0].eof = true;
    EXPECT(receive(run) == 1 && s->wire_eof);

    s = fresh(run, 4);
    push(DATA >> 8);
    env->ends[0].eof = true;
    EXPECT(receive(run) == 1 && s->header == 1);
    EXPECT(receive(run) == 0 && !s->wire_eof);

    s = fresh(run, 4);
    emit(DATA + 4);
    payload(2);
    env->ends[0].eof = true;
    EXPECT(receive(run) == 2);
    EXPECT(receive(run) == 2 && s->remaining == 2);
    EXPECT(receive(run) == 0 && !s->wire_eof && s->remaining == 2);
}

static void credit_limits(struct run *run) {
    sl_Stream *s = fresh(run, 5);
    s->consumed = WINDOW - GRANT;
    emit(DATA + GRANT);
    EXPECT(receive(run) == 2 && s->remaining == GRANT);

    s = fresh(run, 5);
    s->consumed = WINDOW - GRANT + 1;
    emit(DATA + GRANT);
    EXPECT(receive(run) == 0 && !s->remaining);

    s = fresh(run, 5);
    s->buffered = WINDOW;
    emit(DATA + 1);
    EXPECT(receive(run) == 0 && !s->remaining);

    s = fresh(run, 5);
    s->buffered = WINDOW - 1;
    s->head = 1;
    data(1);
    EXPECT(receive(run) == 2 && s->remaining == 1);
    EXPECT(receive(run) == 1 && s->buffered == WINDOW);

    s = fresh(run, 5);
    s->buffered = WINDOW;
    emit(DATA);
    EXPECT(receive(run) == 2 && s->got_fin);

    s = fresh(run, 5);
    s->outstanding = GRANT;
    emit(ACK);
    EXPECT(receive(run) == 2 && !s->outstanding);

    s = fresh(run, 5);
    s->outstanding = WINDOW;
    for (int i = 0; i < 5; ++i) emit(ACK);
    for (int i = 0; i < 4; ++i) EXPECT(receive(run) == 2);
    EXPECT(!s->outstanding);
    EXPECT(receive(run) == 0 && !s->outstanding);

    s = fresh(run, 5);
    s->outstanding = 1;
    emit(STOP);
    EXPECT(receive(run) == 2 && s->got_stop);
    EXPECT(env->ends[1].shut[0] == STOP_SHUTDOWNS);
}

static void oversized(struct run *run) {
    for (unsigned frame = DATA + GRANT + 1; frame < STOP; frame += frame < DATA + GRANT + 4 ? 1 : 2731) {
        sl_Stream *s = fresh(run, 6);
        emit(frame);
        payload(64);
        EXPECT(receive(run) == 0 && !s->remaining && !s->buffered);
    }
    sl_Stream *s = fresh(run, 6);
    data(GRANT);
    EXPECT(receive(run) == 2 && s->remaining == GRANT);
    EXPECT(receive(run) == GRANT && s->buffered == GRANT);
}

static void trap_then_valid(struct run *run) {
    if (!run->engine->traps) return;
    sl_Stream *s = fresh(run, 7);
    s->header = 5;
    data(8);
    long count = run->engine->receive(s);
    printf("trap: sl_receive on a corrupt header offset returned %ld, code %d, %zu I/O calls\n", count, trapped, env->calls);
    EXPECT(trapped && count == 0);
    EXPECT(!env->calls && !s->remaining && !s->buffered && s->header == 5);

    count = run->engine->receive(NULL);
    EXPECT(trapped && count == 0 && !env->calls);

    s = fresh(run, 7);
    data(8);
    count = receive(run);
    printf("trap: the next valid request returned %ld, code %d\n", count, trapped);
    EXPECT(count == 2 && s->remaining == 8);
    EXPECT(receive(run) == 8 && s->buffered == 8);
}

static const struct { const char *name; void (*body)(struct run *run); } fixtures[] = {
    {"fragmented input", fragmented},
    {"malformed input", malformed},
    {"end of input", end_of_input},
    {"exact credit limits", credit_limits},
    {"oversized frames", oversized},
    {"trap then valid request", trap_then_valid},
};

static void *check_fixtures(void *thread) {
    for (size_t i = 0; i < sizeof(fixtures) / sizeof(*fixtures); ++i) {
        fixture = fixtures[i].name;
        for (int j = 0; j < 2; ++j) fixtures[i].body(&runs[j]);
    }
    return thread;
}

int main(void) {
    pthread_t thread;
    for (int i = 0; i < 2; ++i) runs[i].engine = &engines[i];
    check_fixtures(NULL);
    if (pthread_create(&thread, NULL, check_fixtures, NULL) || pthread_join(thread, NULL)) die("second thread");
    printf("fixtures: %zu fixtures on 2 implementations and 2 threads, %u checks, %u failures\n",
        sizeof(fixtures) / sizeof(*fixtures), checks, failures);
    return failures != 0;
}
