FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

FROM base AS network
RUN apk add --no-cache gcc musl-dev linux-headers libevent-dev
COPY network.c network.h /
RUN cc -Os -std=c17 -Wall -Wextra -Werror -s /network.c -levent_core -o /network

FROM base AS system
RUN apk add --no-cache --no-scripts linux-virt docker-engine containerd runc iptables ip6tables nftables socat kmod e2fsprogs ca-certificates curl jq libevent
ADD --chmod=755 --checksum=sha256:4e5aa1ae3ad2f665f4d33d4305bf371ae7e2e83c7d73335f5e296d6ee34e8fca https://github.com/containers/crun/releases/download/1.32/crun-1.32-linux-arm64-disable-systemd /usr/bin/crun
COPY --from=network /network /sbin/network
COPY inittab rosetta.json /etc/
COPY --chmod=755 boot shutdown lease idle cache-runtime /sbin/

FROM base AS builder
RUN apk add --no-cache busybox-static e2fsprogs kmod cpio gzip
COPY --from=system / /system/
COPY --chmod=755 init /early/init
COPY assemble /assemble
RUN sh /assemble

FROM scratch
COPY --from=builder /out/ /
