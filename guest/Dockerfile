FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

FROM base AS kernel
RUN apk add --no-cache --no-scripts linux-virt linux-virt-dev gcc make musl-dev binutils
COPY Kbuild flow.c swap.c swap.h /src/
RUN make -C /lib/modules/*/build M=/src modules && strip --strip-debug /src/*.ko

FROM base AS network
RUN apk add --no-cache gcc musl-dev linux-headers libevent-dev nftables-dev
COPY network.c network.h datagram.c routes.c /
RUN cc -Os -std=c17 -Wall -Wextra -Werror -s /network.c /datagram.c /routes.c -levent_core -lnftables -o /network

FROM network AS tasks
RUN apk add --no-cache libseccomp-dev jq json-c-dev libmnl-dev
ADD --checksum=sha256:3320527d4568265ac97a077609b1bfd4cfd0d789eeb9239b7e094b1526675406 https://raw.githubusercontent.com/moby/profiles/8c7b0d245fcc96dcb12ded02e1c2a976933cda90/seccomp/default.json /profile.json

COPY task-filter.c /
RUN cc -O2 -std=c17 -Wall -Wextra -Werror /task-filter.c -lseccomp -o /filter && \
    jq -r '.syscalls[] | select(.action == "SCMP_ACT_ALLOW" and .includes == null and .excludes == null and .args == null) | .names[]' /profile.json | /filter >/task.bpf

COPY tasks.c tasks.h task-network.c /
RUN cc -O2 -std=c17 -Wall -Wextra -Werror -s /tasks.c /task-network.c -ljson-c -lmnl -o /tasks

FROM base AS jobs
RUN apk add --no-cache go
COPY jobs/go.mod jobs/go.sum /src/
RUN cd /src && go mod download
COPY jobs/ /src/
RUN --mount=type=cache,target=/root/.cache/go-build cd /src && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /jobs .

FROM base AS system
RUN apk add --no-cache --no-scripts docker-engine containerd runc iptables ip6tables nftables kmod e2fsprogs ca-certificates curl jq libevent
ADD --chmod=755 --checksum=sha256:4e5aa1ae3ad2f665f4d33d4305bf371ae7e2e83c7d73335f5e296d6ee34e8fca https://github.com/containers/crun/releases/download/1.32/crun-1.32-linux-arm64-disable-systemd /usr/bin/crun
RUN apk add --no-cache --no-scripts bubblewrap containerd-ctr dnsmasq json-c libmnl
COPY --from=kernel /boot/vmlinuz-virt /boot/
COPY --from=kernel /lib/modules/ /lib/modules/
COPY --from=kernel /src/flow.ko /src/swap.ko /lib/
COPY --from=network /network /sbin/network
COPY --from=tasks /task.bpf /etc/task.bpf
COPY --from=tasks /tasks /sbin/tasks
COPY --from=jobs /jobs /sbin/jobs
COPY inittab rosetta.json /etc/
COPY --chmod=755 boot shutdown lease idle cache-runtime task-image task-bridge /sbin/

FROM base AS builder
RUN apk add --no-cache busybox-static e2fsprogs kmod cpio gzip
COPY --from=system / /system/
COPY --chmod=755 init /early/init
COPY assemble /assemble
RUN sh /assemble

FROM scratch
COPY --from=builder /out/ /
