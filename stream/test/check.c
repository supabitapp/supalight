#define _POSIX_C_SOURCE 200809L
#include "../stream.h"
#include "env.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>

enum { WIRE = 3, LOCAL = 4, GRANT = 16384, WINDOW = 4 * GRANT, DATA = 0x8000, DRAIN = 0xfffd, STOP = 0xfffe, ACK = 0xffff };
enum { READ, WRITE, SHUT, UNBOUND };
enum { UNLIMITED = SIZE_MAX };
#ifdef __APPLE__
enum { STOP_SHUTDOWNS = 0, UNBOUNDS = 0 };
static const uint64_t pin = 0xa5ead5e9d1694b01;
#else
enum { STOP_SHUTDOWNS = 1, UNBOUNDS = 1 };
static const uint64_t pin = 0x5e99ccb816fb7f45;
#endif

struct end {
    size_t readable, writable;
    int read_fault, write_fault;
    bool eof;
    unsigned shut[2], unbound;
    uint8_t sent[4096];
    size_t sent_size;
};

struct peer {
    uint8_t header[2];
    size_t header_size, payload, credit, unacked;
    bool stopped, finished, sent_stop, sent_fin, sent_drain;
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
    unsigned (*pump)(void *state);
    bool traps;
};

struct run {
    const struct engine *engine;
    uint64_t digest;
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
    else if (frame != DRAIN) die("malformed frame on the wire");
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

int env_setsockopt(int fd, int level, int option, const void *value, socklen_t size) {
    (void)value;
    (void)size;
    enter(UNBOUND, fd, env->state, 0)->unbound++;
    note(level);
    note(option);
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

static unsigned blood_pump(void *state) {
    unsigned mask = sl_pump(state);
    trapped = blood_last_trap_code();
    return mask;
}

static long old_receive(void *state) {
    long count = reference_receive(state);
    trapped = 0;
    return count < 0 ? env->failure : count;
}

static unsigned old_pump(void *state) {
    trapped = 0;
    return reference_pump(state);
}

static const struct engine engines[] = {
    {"reference", old_receive, old_pump, false},
    {"blood", blood_receive, blood_pump, true},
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

static unsigned pump(struct run *run) {
    env = &run->env;
    unsigned mask = run->engine->pump(&run->state);
    EXPECT(!trapped);
    return mask;
}

static bool sent(struct run *run, const char *bytes, size_t size) {
    return run->env.ends[0].sent_size == size && !memcmp(run->env.ends[0].sent, bytes, size);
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
        {0xfffc, WINDOW, false, false}, {ACK, 0, false, false}, {ACK, GRANT - 1, false, false},
        {DRAIN, 0, false, true}, {STOP, GRANT, true, false}, {DATA, 0, false, true}, {DATA + 1, 0, false, true},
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
    s->consumed = 2 * WINDOW;
    unsigned mask = run->engine->pump(s);
    printf("trap: sl_pump on impossible credit returned %u, code %d, %zu I/O calls, %zu bytes sent (%s)\n",
        mask, trapped, env->calls, env->ends[0].sent_size, blood_last_trap_msg());
    EXPECT(trapped && mask == 0);
    EXPECT(!env->calls && !env->ends[0].sent_size && !s->length && s->consumed == 2 * WINDOW);

    mask = run->engine->pump(NULL);
    EXPECT(trapped && mask == 0 && !env->calls);

    s = fresh(run, 7);
    data(GRANT);
    EXPECT(receive(run) == 2 && s->remaining == GRANT);
    mask = pump(run);
    printf("trap: the next valid request returned %u, code %d, delivered %zu bytes and granted %zu\n",
        mask, trapped, env->delivered, env->ends[0].sent_size / 2 * GRANT);
    EXPECT(mask == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(env->delivered == GRANT && !s->consumed && sent(run, "\xff\xff", 2));
}

static void credit_flow(struct run *run) {
    sl_Stream *s = fresh(run, 8);
    s->outstanding = WINDOW - 5;
    env->pending = 100;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(s->outstanding == WINDOW && env->pending == 95);
    EXPECT(env->ends[0].sent_size == 7 && !memcmp(env->ends[0].sent, "\x80\x05", 2));

    s = fresh(run, 8);
    data(GRANT - 1);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(s->consumed == GRANT - 1 && !env->ends[0].sent_size);
    data(1);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(!s->consumed && sent(run, "\xff\xff", 2));

    s = fresh(run, 8);
    env->ends[1].writable = 0;
    for (int i = 0; i < 4; ++i) data(GRANT);
    emit(DATA + 1);
    EXPECT(pump(run) == 0);
    EXPECT(s->buffered == WINDOW && !env->ends[0].sent_size);
}

static void close_ordering(struct run *run) {
    sl_Stream *s = fresh(run, 9);
    env->ends[1].eof = true;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(s->sent_fin && sent(run, "\x80\x00", 2));
    EXPECT(!env->ends[0].shut[1] && !env->ends[1].shut[1]);
    data(3);
    emit(DATA);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(env->delivered == 3 && env->ends[1].shut[1] == 1 && env->ends[0].shut[1] == 1);
    env->ends[0].eof = true;
    EXPECT(pump(run) == 0);

    s = fresh(run, 9);
    emit(DATA);
    env->pending = 3;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(s->got_fin && env->ends[1].shut[1] == 1 && !env->ends[0].shut[1]);
    EXPECT(env->ends[0].sent_size == 5 && !memcmp(env->ends[0].sent, "\x80\x03", 2));
    env->ends[1].eof = true;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(env->ends[0].shut[1] == 1 && !memcmp(env->ends[0].sent + 5, "\x80\x00", 2));

    s = fresh(run, 9);
    emit(DATA);
    env->ends[1].eof = true;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(s->sent_fin && s->got_fin && env->ends[1].shut[1] == 1 && env->ends[0].shut[1] == 1);
    env->ends[0].eof = true;
    EXPECT(pump(run) == 0);
}

static void rejection(struct run *run) {
    sl_Stream *s = fresh(run, 10);
    data(10);
    env->ends[1].write_fault = EPIPE;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(s->local_shutdown && !env->delivered && sent(run, "\xff\xfe", 2));

    s = fresh(run, 10);
    env->pending = 10;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    emit(STOP);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(s->got_stop && s->sent_fin && env->ends[0].sent_size == 14);
    EXPECT(!memcmp(env->ends[0].sent + 12, "\x80\x00", 2));
    EXPECT(env->ends[1].shut[0] == STOP_SHUTDOWNS);
}

static void stalls(struct run *run) {
    sl_Stream *s = fresh(run, 11);
    env->pending = 3 * GRANT;
    env->ends[0].writable = 0;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_WIRE_WRITE));
    EXPECT(s->outstanding == GRANT && s->length == GRANT + 2 && env->pending == 2 * GRANT);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_WIRE_WRITE));
    EXPECT(s->outstanding == GRANT && env->pending == 2 * GRANT);
    env->ends[0].writable = 7;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_WIRE_WRITE));
    EXPECT(s->offset == 7 && s->length == GRANT - 5);
    env->ends[0].writable = UNLIMITED;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(s->outstanding == 3 * GRANT && !env->pending && env->forwarded == 3 * GRANT);

    s = fresh(run, 11);
    env->ends[1].readable = 0;
    env->ends[1].read_fault = EINTR;
    env->ends[0].read_fault = EINTR;
    data(4);
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_READ));
    EXPECT(env->delivered == 4 && s->consumed == 4);
}

static void drain(struct run *run) {
    sl_Stream *s = fresh(run, 12);
    s->outstanding = WINDOW;
    EXPECT(pump(run) == (1 << SL_WIRE_READ | 1 << SL_LOCAL_END));
    EXPECT(!env->ends[0].sent_size);
    s->local_ended = true;
    EXPECT(pump(run) == 1 << SL_WIRE_READ);
    EXPECT(s->sent_drain && sent(run, "\xff\xfd", 2));
    EXPECT(pump(run) == 1 << SL_WIRE_READ && env->ends[0].sent_size == 2);

    s = fresh(run, 12);
    s->local_gone = true;
    env->ends[1].eof = true;
    EXPECT(pump(run) == 1 << SL_WIRE_READ);
    EXPECT(s->local_shutdown && s->sent_fin && sent(run, "\xff\xfe\x80\x00", 4));

    s = fresh(run, 12);
    emit(STOP);
    EXPECT(receive(run) == 2 && s->got_stop && env->ends[1].shut[0] == STOP_SHUTDOWNS);

    s = fresh(run, 12);
    emit(DRAIN);
    EXPECT(receive(run) == 2 && s->got_drain && env->ends[1].unbound == UNBOUNDS);
    emit(DRAIN);
    EXPECT(receive(run) == 0 && env->ends[1].unbound == UNBOUNDS);

    s = fresh(run, 12);
    emit(DATA);
    EXPECT(receive(run) == 2 && s->got_fin && !env->ends[1].unbound);

    s = fresh(run, 12);
    s->buffered = 1;
    emit(DATA);
    EXPECT(receive(run) == 2 && s->got_fin && env->ends[1].unbound == UNBOUNDS);
}

static const struct { const char *name; void (*body)(struct run *run); } fixtures[] = {
    {"fragmented input", fragmented},
    {"malformed input", malformed},
    {"end of input", end_of_input},
    {"exact credit limits", credit_limits},
    {"oversized frames", oversized},
    {"trap then valid request", trap_then_valid},
    {"credit flow", credit_flow},
    {"close ordering", close_ordering},
    {"rejection", rejection},
    {"stalls", stalls},
    {"drain", drain},
};

enum fault {
    CLEAN, BAD_HEADER, OVERSIZED, UNEARNED_ACK, OVER_WINDOW, DATA_AFTER_FIN, STOP_TWICE, DRAIN_TWICE, DRAIN_AFTER_FIN,
    WIRE_EOF, EOF_IN_HEADER, EOF_IN_PAYLOAD, READ_ERROR, WRITE_ERROR, FAULTS
};

struct plan {
    uint64_t random;
    uint32_t seed;
    bool guest, ragged, silent;
    size_t outbound, inbound;
    unsigned stall[2][2];
    struct { unsigned end, operation, from, until; } freeze;
    unsigned local_eof, peer_fin, local_reject, peer_stop;
    int reject_error;
    enum fault fault;
    unsigned fault_at, fault_end;
    int fault_error;
    unsigned local_end, peer_drain;
    bool local_gone;
};

struct tally {
    size_t traces, events, calls, stalls, clean, aborted, capped;
    size_t local_first, peer_first, together, stopped, rejected, drains_sent, drains_got, gone;
};

static void inject(struct plan *plan) {
    plan->silent = plan->fault < READ_ERROR;
    switch (plan->fault) {
    case BAD_HEADER:
        emit(roll(&plan->random, DATA));
        break;
    case OVERSIZED:
        emit(DATA + GRANT + 1 + roll(&plan->random, STOP - DATA - GRANT - 1));
        payload(32);
        break;
    case UNEARNED_ACK:
        for (int i = 0; i < 5; ++i) emit(ACK);
        break;
    case OVER_WINDOW:
        for (int i = 0; i < 5; ++i) data(GRANT);
        break;
    case DATA_AFTER_FIN:
        emit(DATA);
        data(1);
        break;
    case STOP_TWICE:
        emit(STOP);
        emit(STOP);
        break;
    case DRAIN_TWICE:
        emit(DRAIN);
        emit(DRAIN);
        break;
    case DRAIN_AFTER_FIN:
        emit(DATA);
        emit(DRAIN);
        break;
    case EOF_IN_HEADER:
        push(DATA >> 8);
        env->ends[0].eof = true;
        break;
    case EOF_IN_PAYLOAD:
        emit(DATA + 100);
        payload(10);
        env->ends[0].eof = true;
        break;
    case WIRE_EOF:
        env->ends[0].eof = true;
        break;
    case READ_ERROR:
        env->ends[plan->fault_end].read_fault = plan->fault_error;
        break;
    case WRITE_ERROR:
        env->ends[plan->fault_end].write_fault = plan->fault_error;
        break;
    case CLEAN:
    case FAULTS:
        break;
    }
}

static void churn(struct plan *plan, unsigned event) {
    for (unsigned i = 0; i < 2; ++i) {
        size_t *budgets[] = {&env->ends[i].readable, &env->ends[i].writable};
        for (unsigned j = 0; j < 2; ++j) {
            bool frozen = plan->freeze.end == i && plan->freeze.operation == j &&
                plan->freeze.from <= event && event < plan->freeze.until;
            bool stalled = roll(&plan->random, 100) < plan->stall[i][j];
            uint64_t kind = roll(&plan->random, 3), small = 1 + roll(&plan->random, 8);
            size_t large = 1 + roll(&plan->random, 3 * GRANT);
            *budgets[j] = frozen || stalled ? 0 : !plan->ragged || !kind ? UNLIMITED : kind == 1 ? small : large;
        }
    }
    if (plan->outbound) {
        size_t size = 1 + roll(&plan->random, 2 * GRANT);
        if (size > plan->outbound) size = plan->outbound;
        env->pending += size;
        plan->outbound -= size;
    } else if (event >= plan->local_eof) {
        env->ends[1].eof = true;
    }
    if (event == plan->local_reject) env->ends[1].write_fault = plan->reject_error;
    struct peer *peer = &env->peer;
    for (uint64_t frames = plan->silent ? 0 : 1 + roll(&plan->random, 4); frames; --frames) {
        if (peer->unacked >= GRANT && roll(&plan->random, 3)) {
            emit(ACK);
            peer->unacked -= GRANT;
        } else if (plan->peer_stop && event >= plan->peer_stop && !peer->sent_stop && peer->unacked) {
            emit(STOP);
            peer->sent_stop = true;
        } else if (plan->peer_drain && event >= plan->peer_drain && !peer->sent_drain && !peer->sent_fin) {
            emit(DRAIN);
            peer->sent_drain = true;
        } else if (peer->sent_fin) {
            break;
        } else if (peer->stopped || (!plan->inbound && event >= plan->peer_fin)) {
            emit(DATA);
            peer->sent_fin = true;
        } else if (plan->inbound && peer->credit) {
            size_t size = 1 + roll(&plan->random, GRANT);
            if (size > plan->inbound) size = plan->inbound;
            if (size > peer->credit) size = peer->credit;
            data(size);
            peer->credit -= size;
            plan->inbound -= size;
        }
    }
    if (peer->sent_fin && peer->finished) env->ends[0].eof = true;
    if (plan->fault && event == plan->fault_at) inject(plan);
}

static uint64_t fold(uint64_t digest, const void *data, size_t size) {
    const uint8_t *bytes = data;
    for (size_t i = 0; i < size; ++i) digest = (digest ^ bytes[i]) * 0x100000001b3ull;
    return digest;
}

static bool trace(struct plan plan, const char *name, struct tally *tally) {
    enum { LIMIT = 800 };
    struct plan plans[2] = {plan, plan};
    bool open[2] = {!plan.guest, !plan.guest};
    unsigned mask = 1, event = 0, sent_fin = 0, got_fin = 0;
    sl_Stream *s = &runs[0].state;
    for (int i = 0; i < 2; ++i) {
        fresh(&runs[i], plan.seed);
        env->ragged = plan.ragged;
    }
    while (mask && event < LIMIT) {
        event++;
        for (int i = 0; i < 2; ++i) {
            sl_Stream *state = &runs[i].state;
            env = &runs[i].env;
            churn(&plans[i], event);
            if (plan.local_end && event >= plan.local_end) {
                state->local_ended = true;
                state->local_gone = plan.local_gone;
            }
            mask = 1;
            if (!open[i]) {
                long count = runs[i].engine->receive(state);
                note(count);
                if (trapped) break;
                if (count == SL_IO_AGAIN || count == SL_IO_INTERRUPTED) continue;
                if (count <= 0 || state->wire_eof || state->got_fin) mask = 0;
                else open[i] = state->buffered;
            }
            if (open[i]) mask = runs[i].engine->pump(state);
            note(mask);
            if (trapped) break;
            runs[i].digest = fold(runs[i].digest, &env->log, sizeof(env->log));
            runs[i].digest = fold(runs[i].digest, state, offsetof(sl_Stream, output));
        }
        const char *difference = trapped ? blood_last_trap_msg() :
            runs[0].env.log != runs[1].env.log || runs[0].env.calls != runs[1].env.calls ? "I/O and results differ" :
            memcmp(s, &runs[1].state, sizeof(*s)) ? "state differs" : NULL;
        if (difference) {
            printf("FAIL trace %s seed %u event %u: %s\n", name, plan.seed, event, difference);
            return false;
        }
        if (!sent_fin && s->sent_fin) sent_fin = event;
        if (!got_fin && s->got_fin) got_fin = event;
    }
    for (int i = 0; i < 2; ++i) runs[i].digest = fold(runs[i].digest, &runs[i].state, sizeof(runs[i].state));
    bool clean = !mask && s->sent_fin && s->got_fin && s->wire_eof;
    tally->traces++;
    tally->events += event;
    tally->calls += runs[0].env.calls;
    tally->stalls += runs[0].env.stalls;
    tally->clean += clean;
    tally->capped += mask != 0;
    tally->aborted += !mask && !clean;
    tally->local_first += sent_fin && got_fin && sent_fin < got_fin;
    tally->peer_first += sent_fin && got_fin && got_fin < sent_fin;
    tally->together += sent_fin && sent_fin == got_fin;
    tally->stopped += s->got_stop;
    tally->rejected += runs[0].env.peer.stopped;
    tally->drains_sent += s->sent_drain;
    tally->drains_got += s->got_drain;
    tally->gone += s->local_gone;
    return true;
}

static const struct { const char *name; struct plan plan; } scenarios[] = {
    {"echo", {.outbound = 200000, .inbound = 200000}},
    {"idle close", {.outbound = 0}},
    {"wire write stall", {.outbound = 300000, .inbound = 50000, .freeze = {0, WRITE, 4, 90}}},
    {"wire read stall", {.outbound = 50000, .inbound = 300000, .freeze = {0, READ, 4, 90}}},
    {"local write stall", {.outbound = 50000, .inbound = 400000, .freeze = {1, WRITE, 4, 120}}},
    {"local read stall", {.outbound = 300000, .inbound = 50000, .freeze = {1, READ, 4, 90}}},
    {"intermittent stalls", {.outbound = 300000, .inbound = 300000, .stall = {{50, 50}, {50, 50}}}},
    {"local rejection", {.outbound = 100000, .inbound = 300000, .local_reject = 6, .reject_error = EPIPE}},
    {"local reset", {.outbound = 100000, .inbound = 300000, .local_reject = 6, .reject_error = ECONNRESET}},
    {"peer rejection", {.outbound = 300000, .inbound = 100000, .peer_stop = 6}},
    {"both reject", {.outbound = 300000, .inbound = 300000, .local_reject = 6, .reject_error = EPIPE, .peer_stop = 6}},
    {"half-close local first", {.outbound = 1000, .inbound = 300000}},
    {"half-close peer first", {.outbound = 300000, .inbound = 1000}},
    {"simultaneous close", {.outbound = 60000, .inbound = 60000, .local_eof = 40, .peer_fin = 40}},
    {"simultaneous empty close", {.local_eof = 3, .peer_fin = 3}},
    {"bad header", {.outbound = 100000, .inbound = 100000, .fault = BAD_HEADER, .fault_at = 5}},
    {"oversized frame", {.outbound = 100000, .inbound = 100000, .fault = OVERSIZED, .fault_at = 5}},
    {"unearned ack", {.outbound = 100000, .inbound = 100000, .fault = UNEARNED_ACK, .fault_at = 5}},
    {"over window", {.inbound = 100000, .freeze = {1, WRITE, 1, 800}, .fault = OVER_WINDOW, .fault_at = 3}},
    {"data after fin", {.outbound = 100000, .inbound = 100000, .fault = DATA_AFTER_FIN, .fault_at = 5}},
    {"stop twice", {.outbound = 100000, .inbound = 100000, .fault = STOP_TWICE, .fault_at = 5}},
    {"drain twice", {.outbound = 100000, .inbound = 100000, .fault = DRAIN_TWICE, .fault_at = 5}},
    {"drain after fin", {.outbound = 100000, .inbound = 100000, .fault = DRAIN_AFTER_FIN, .fault_at = 5}},
    {"client ended", {.outbound = 300000, .inbound = 50000, .local_end = 6}},
    {"client ended while the wire stalls", {.outbound = 300000, .inbound = 50000, .freeze = {0, READ, 2, 200}, .local_end = 6}},
    {"client gone", {.outbound = 100000, .inbound = 300000, .local_end = 6, .local_gone = true}},
    {"peer drain", {.outbound = 50000, .inbound = 300000, .freeze = {1, WRITE, 4, 120}, .peer_drain = 6}},
    {"wire eof", {.outbound = 100000, .inbound = 100000, .fault = WIRE_EOF, .fault_at = 5}},
    {"eof in header", {.outbound = 100000, .inbound = 100000, .fault = EOF_IN_HEADER, .fault_at = 5}},
    {"eof in payload", {.outbound = 100000, .inbound = 100000, .fault = EOF_IN_PAYLOAD, .fault_at = 5}},
    {"wire read error", {.outbound = 100000, .inbound = 100000, .fault = READ_ERROR, .fault_at = 5, .fault_error = EIO}},
    {"wire read reset", {.outbound = 100000, .inbound = 100000, .fault = READ_ERROR, .fault_at = 5, .fault_error = ECONNRESET}},
    {"wire write error", {.outbound = 100000, .inbound = 100000, .fault = WRITE_ERROR, .fault_at = 5, .fault_error = EIO}},
    {"wire write pipe", {.outbound = 100000, .inbound = 100000, .fault = WRITE_ERROR, .fault_at = 5, .fault_error = EPIPE}},
    {"local read error", {.outbound = 100000, .inbound = 100000, .fault = READ_ERROR, .fault_at = 5, .fault_end = 1, .fault_error = EIO}},
    {"local read reset", {.outbound = 100000, .inbound = 100000, .fault = READ_ERROR, .fault_at = 5, .fault_end = 1, .fault_error = ECONNRESET}},
    {"local read pipe", {.outbound = 100000, .inbound = 100000, .fault = READ_ERROR, .fault_at = 5, .fault_end = 1, .fault_error = EPIPE}},
    {"local write error", {.outbound = 100000, .inbound = 100000, .fault = WRITE_ERROR, .fault_at = 5, .fault_end = 1, .fault_error = EIO}},
};

static struct plan arbitrary(uint32_t seed) {
    static const int errors[] = {EIO, ECONNRESET, EPIPE, ENOTCONN};
    uint64_t random = seed * 0x2545f4914f6cdd1dull + 11;
    struct plan plan = {.seed = seed};
    plan.guest = roll(&random, 2);
    plan.ragged = roll(&random, 4);
    plan.outbound = roll(&random, 2) ? roll(&random, 400000) : roll(&random, 3000);
    plan.inbound = roll(&random, 2) ? roll(&random, 400000) : roll(&random, 3000);
    for (int i = 0; i < 4; ++i) plan.stall[i / 2][i % 2] = roll(&random, 3) ? 0 : roll(&random, 90);
    if (!roll(&random, 4)) {
        plan.freeze.end = roll(&random, 2);
        plan.freeze.operation = roll(&random, 2);
        plan.freeze.from = 1 + roll(&random, 30);
        plan.freeze.until = plan.freeze.from + roll(&random, 100);
    }
    plan.local_eof = roll(&random, 2) ? 0 : roll(&random, 60);
    plan.peer_fin = roll(&random, 2) ? 0 : roll(&random, 60);
    plan.local_reject = roll(&random, 8) ? 0 : 1 + roll(&random, 40);
    plan.reject_error = roll(&random, 2) ? EPIPE : ECONNRESET;
    plan.peer_stop = roll(&random, 8) ? 0 : 1 + roll(&random, 40);
    plan.fault = roll(&random, 3) ? CLEAN : 1 + roll(&random, FAULTS - 1);
    plan.fault_at = 1 + roll(&random, 60);
    plan.fault_end = roll(&random, 2);
    plan.fault_error = errors[roll(&random, 4)];
    plan.random = random;
    plan.local_end = roll(&random, 5) ? 0 : 1 + roll(&random, 60);
    plan.local_gone = roll(&random, 2);
    plan.peer_drain = roll(&random, 6) ? 0 : 1 + roll(&random, 40);
    return plan;
}

static double idle(struct run *run) {
    enum { CALLS = 2000000 };
    struct timespec start, end;
    fresh(run, 12);
    env->ends[0].readable = env->ends[1].readable = 0;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (int i = 0; i < CALLS; ++i) run->engine->pump(&run->state);
    clock_gettime(CLOCK_MONOTONIC, &end);
    return ((end.tv_sec - start.tv_sec) * 1e9 + (end.tv_nsec - start.tv_nsec)) / CALLS;
}

static void *check_fixtures(void *thread) {
    for (size_t i = 0; i < sizeof(fixtures) / sizeof(*fixtures); ++i) {
        fixture = fixtures[i].name;
        for (int j = 0; j < 2; ++j) fixtures[i].body(&runs[j]);
    }
    return thread;
}

int main(void) {
    enum { ARBITRARY = 4000 };
    size_t named = sizeof(scenarios) / sizeof(*scenarios);
    struct tally tally = {0};
    pthread_t thread;
    for (int i = 0; i < 2; ++i) runs[i].engine = &engines[i];
    check_fixtures(NULL);
    if (pthread_create(&thread, NULL, check_fixtures, NULL) || pthread_join(thread, NULL)) die("second thread");
    printf("fixtures: %zu fixtures on 2 implementations and 2 threads, %u checks, %u failures\n",
        sizeof(fixtures) / sizeof(*fixtures), checks, failures);
    for (size_t i = 0; i < 4 * named && !failures; ++i) {
        struct plan plan = scenarios[i / 4].plan;
        plan.seed = 1000 + i;
        plan.random = plan.seed * 0x9e3779b97f4a7c15ull;
        plan.guest = i & 1;
        plan.ragged = i & 2;
        failures += !trace(plan, scenarios[i / 4].name, &tally);
    }
    for (uint32_t seed = 1; seed <= ARBITRARY && !failures; ++seed) failures += !trace(arbitrary(seed), "arbitrary", &tally);
    printf("traces: %zu traces (%zu named, %d arbitrary), %zu events, %zu I/O calls, %u failures\n",
        tally.traces, 4 * named, ARBITRARY, tally.events, tally.calls, failures);
    printf("coverage: %zu stalls, %zu clean closes, %zu aborts, %zu unfinished, %zu peer stops, %zu local rejections, "
        "%zu local-first closes, %zu peer-first closes, %zu simultaneous closes, %zu drains sent, %zu drains received, "
        "%zu clients gone\n",
        tally.stalls, tally.clean, tally.aborted, tally.capped, tally.stopped, tally.rejected,
        tally.local_first, tally.peer_first, tally.together, tally.drains_sent, tally.drains_got, tally.gone);
    if (!failures && !(tally.stalls && tally.clean && tally.aborted && tally.stopped && tally.rejected &&
            tally.local_first && tally.peer_first && tally.together && tally.drains_sent && tally.drains_got && tally.gone)) {
        printf("FAIL a scenario class never ran\n");
        failures++;
    }
    printf("digest: reference %016llx, blood %016llx, pinned %016llx\n", (unsigned long long)runs[0].digest,
        (unsigned long long)runs[1].digest, (unsigned long long)pin);
    if (!failures && (runs[0].digest != pin || runs[1].digest != pin)) {
        printf("FAIL the traces no longer match the pinned digest\n");
        failures++;
    }
    double reference = idle(&runs[0]), blood = idle(&runs[1]);
    printf("idle pump (loaded diagnostic): reference %.1f ns, blood %.1f ns per call\n", reference, blood);
    return failures != 0;
}
