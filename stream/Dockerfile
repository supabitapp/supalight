FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

FROM base AS build
RUN apk add --no-cache gcc musl-dev binutils file
COPY --from=blood libstream.a /blood/
COPY stream.h stream_abi.h io.c /stream/
COPY test/*.c test/*.h /stream/test/
RUN cc -O2 -std=c17 -Wall -Wextra -Werror -pthread -Wl,--gc-sections /stream/test/*.c /blood/libstream.a -o /check && \
    { file /check; readelf -d /check; } >/check.txt

FROM base AS run
COPY --from=build /check /check.txt /
RUN /check >>/check.txt || { cat /check.txt; exit 1; }

FROM scratch
COPY --from=run /check /check.txt /
