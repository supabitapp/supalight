FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 AS base

FROM base AS system
RUN apk add --no-cache --no-scripts linux-virt docker-engine containerd runc iptables ip6tables socat kmod e2fsprogs ca-certificates
COPY inittab /etc/inittab
COPY --chmod=755 boot shutdown lease /sbin/

FROM base AS builder
RUN apk add --no-cache busybox-static e2fsprogs kmod cpio gzip
COPY --from=system / /system/
COPY --chmod=755 init /early/init
COPY assemble /assemble
RUN sh /assemble

FROM scratch
COPY --from=builder /out/ /
