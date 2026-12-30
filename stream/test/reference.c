#include "env.h"
#include "stream_abi.h"
#include <arpa/inet.h>
#include <errno.h>
#include <stdbool.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define read env_read
#define write env_write
#define shutdown env_shutdown
#define setsockopt env_setsockopt
#define sl_receive receive
#define sl_pump pump
#include "../../guest/stream.h"

#define SAME(field) \
    _Static_assert(offsetof(struct sl_stream, field) == offsetof(sl_Stream, field) && \
        sizeof(((struct sl_stream *)0)->field) == sizeof(((sl_Stream *)0)->field), #field)
SAME(wire);
SAME(local);
SAME(sent_fin);
SAME(got_fin);
SAME(local_shutdown);
SAME(wire_shutdown);
SAME(wire_eof);
SAME(stop_pending);
SAME(got_stop);
SAME(local_ended);
SAME(local_gone);
SAME(sent_drain);
SAME(got_drain);
SAME(outstanding);
SAME(consumed);
SAME(offset);
SAME(length);
SAME(head);
SAME(buffered);
SAME(header);
SAME(remaining);
SAME(frame);
SAME(output);
SAME(input);
_Static_assert(sizeof(struct sl_stream) == sizeof(sl_Stream), "size");

long reference_receive(void *state) {
    return receive(state);
}

unsigned reference_pump(void *state) {
    return pump(state);
}
