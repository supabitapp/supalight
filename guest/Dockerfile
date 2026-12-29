FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 AS base

FROM base AS system
RUN apk add --no-cache --no-scripts linux-virt docker-engine containerd runc iptables ip6tables socat kmod e2fsprogs ca-certificates
ADD --chmod=755 --checksum=sha256:4e5aa1ae3ad2f665f4d33d4305bf371ae7e2e83c7d73335f5e296d6ee34e8fca https://github.com/containers/crun/releases/download/1.32/crun-1.32-linux-arm64-disable-systemd /usr/bin/crun
COPY containerd.toml /etc/containerd.toml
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
