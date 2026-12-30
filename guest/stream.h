#pragma once
#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum { SL_WIRE_READ, SL_WIRE_WRITE, SL_LOCAL_READ, SL_LOCAL_WRITE, SL_EVENTS, SL_LOCAL_END = SL_EVENTS };
enum {
    SL_GRANT = 16384, SL_WINDOW = 4 * SL_GRANT, SL_DATA = 0x8000,
    SL_DRAIN = 0xfffd, SL_STOP = 0xfffe, SL_ACK = 0xffff
};

struct sl_stream {
    int wire, local;
    bool sent_fin, got_fin, local_shutdown, wire_shutdown, wire_eof;
    bool stop_pending, got_stop;
    bool local_ended, local_gone, sent_drain, got_drain;
    size_t outstanding, consumed;
    size_t offset, length;
    size_t head, buffered;
    size_t header, remaining;
    uint16_t frame;
    unsigned char output[2 + SL_GRANT];
    unsigned char input[SL_WINDOW];
};

static void sl_frame(struct sl_stream *s, uint16_t length) {
    uint16_t header = htons(SL_DATA | length);
    memcpy(s->output, &header, sizeof(header));
    s->offset = 0;
    s->length = sizeof(header) + (length >= SL_DRAIN ? 0 : length);
}

static void sl_unbound(int fd) {
#ifdef SO_SNDBUFFORCE
    setsockopt(fd, SOL_SOCKET, SO_SNDBUFFORCE, &(int){INT_MAX}, sizeof(int));
#else
    (void)fd;
#endif
}

static ssize_t sl_receive(struct sl_stream *s) {
    if (s->remaining) {
        size_t tail = (s->head + s->buffered) % SL_WINDOW;
        size_t n = SL_WINDOW - tail;
        ssize_t count = read(s->wire, s->input + tail, n < s->remaining ? n : s->remaining);
        if (count > 0) {
            s->remaining -= count;
            s->buffered += count;
        }
        return count;
    }
    ssize_t count = read(s->wire, (char *)&s->frame + s->header, sizeof(s->frame) - s->header);
    if (!count && !s->header) {
        s->wire_eof = true;
        return 1;
    }
    if (count <= 0) return count;
    s->header += count;
    if (s->header < sizeof(s->frame)) return count;
    s->header = 0;
    uint16_t frame = ntohs(s->frame);
    if (frame == SL_ACK) {
        if (s->outstanding < SL_GRANT) return 0;
        s->outstanding -= SL_GRANT;
    } else if (frame == SL_STOP) {
        if (s->got_stop) return 0;
        s->got_stop = true;
#ifndef __APPLE__
        shutdown(s->local, SHUT_RD);
#endif
    } else if (frame == SL_DRAIN) {
        if (s->got_drain || s->got_fin) return 0;
        s->got_drain = true;
        sl_unbound(s->local);
    } else {
        if (s->got_fin || frame < SL_DATA || frame > SL_DATA + SL_GRANT) return 0;
        size_t length = frame - SL_DATA;
        if (s->buffered + s->consumed + length > SL_WINDOW) return 0;
        s->got_fin = !length;
        s->remaining = length;
        if (s->got_fin && s->buffered) sl_unbound(s->local);
    }
    return count;
}

static ssize_t sl_move(struct sl_stream *s, unsigned event) {
    if (event == SL_WIRE_READ) return sl_receive(s);
    if (event == SL_WIRE_WRITE) {
        ssize_t count = write(s->wire, s->output + s->offset, s->length);
        if (count > 0) {
            s->offset += count;
            s->length -= count;
        }
        return count;
    }
    if (event == SL_LOCAL_READ) {
        if (s->got_stop) return 1;
        size_t space = SL_WINDOW - s->outstanding;
        ssize_t count = read(s->local, s->output + 2, space < SL_GRANT ? space : SL_GRANT);
        if (count < 0 && errno == ECONNRESET) count = 0;
        if (count < 0) return count;
        s->sent_fin = !count;
        s->outstanding += count;
        sl_frame(s, count);
        return 1;
    }
    size_t n = SL_WINDOW - s->head;
    ssize_t count = write(s->local, s->input + s->head, n < s->buffered ? n : s->buffered);
    if (count > 0) {
        s->head = (s->head + count) % SL_WINDOW;
        s->buffered -= count;
        s->consumed += count;
    } else if (count < 0 && (errno == EPIPE || errno == ECONNRESET)) {
        s->local_shutdown = true;
        s->stop_pending = true;
        return 1;
    }
    return count;
}

static unsigned sl_interests(struct sl_stream *s) {
    if (s->local_gone && !s->local_shutdown) {
        s->local_shutdown = true;
        s->stop_pending = true;
    }
    unsigned mask = s->buffered && !s->local_shutdown ? 1 << SL_LOCAL_WRITE : 0;
    if (s->wire_eof && !(s->got_fin && s->sent_fin)) return mask;
    if (s->got_fin && !s->buffered && !s->local_shutdown) {
        shutdown(s->local, SHUT_WR);
        s->local_shutdown = true;
    }
    if (!s->length && s->stop_pending && !s->got_fin) {
        sl_frame(s, SL_STOP);
        s->stop_pending = false;
    } else if (!s->length && s->got_stop && !s->sent_fin) {
        sl_frame(s, 0);
        s->sent_fin = true;
    } else if (!s->length && !s->got_fin && !s->local_shutdown && s->consumed >= SL_GRANT) {
        sl_frame(s, SL_ACK);
        s->consumed -= SL_GRANT;
    } else if (!s->length && s->local_ended && !s->sent_drain && !s->sent_fin && !s->got_stop &&
               s->outstanding == SL_WINDOW) {
        sl_frame(s, SL_DRAIN);
        s->sent_drain = true;
    }
    if (s->sent_fin && s->got_fin && !s->length && !s->wire_shutdown) {
        shutdown(s->wire, SHUT_WR);
        s->wire_shutdown = true;
    }
    if (!s->wire_eof) mask |= 1 << SL_WIRE_READ;
    if (s->length) mask |= 1 << SL_WIRE_WRITE;
    else if (!s->sent_fin && s->outstanding < SL_WINDOW) mask |= 1 << SL_LOCAL_READ;
    bool stalled = !s->got_stop && !s->local_ended && s->outstanding == SL_WINDOW;
    if (mask && !s->local_gone && (s->sent_fin || stalled)) mask |= 1 << SL_LOCAL_END;
    return mask;
}

static unsigned sl_pump(struct sl_stream *s) {
    unsigned blocked = ~0U << SL_EVENTS;
    for (unsigned round = 0; round < 32; ++round) {
        unsigned mask = sl_interests(s);
        if (!(mask & ~blocked)) return mask;
        for (unsigned i = 0; i < SL_EVENTS; ++i) {
            if (!(mask & ~blocked & (1 << i))) continue;
            ssize_t n = sl_move(s, i);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) blocked |= 1 << i;
            else if (n <= 0) return 0;
        }
    }
    return sl_interests(s);
}
