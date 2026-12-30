FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

FROM base AS kernel
RUN apk add --no-cache build-base bc bison flex perl coreutils findutils openssl openssl-dev elfutils-dev linux-headers kmod xz gmp-dev mpfr-dev mpc1-dev
ADD --checksum=sha256:8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.11.tar.xz /linux.tar.xz
WORKDIR /linux
COPY kernel.config /kernel.config
ENV KBUILD_BUILD_TIMESTAMP="2026-12-23 00:00:00 UTC" KBUILD_BUILD_USER=supalight KBUILD_BUILD_HOST=builder KBUILD_BUILD_VERSION=1 SOURCE_DATE_EPOCH=1797984000 KCFLAGS=-frandom-seed=1797984000
ARG KERNEL_JOBS=7
RUN tar -xJf /linux.tar.xz --strip-components=1 && \
    cp /kernel.config .config && make -s olddefconfig && \
    grep -Fxf /kernel.config .config | diff -u /kernel.config - && \
    sha256sum .config && make -s -j"$KERNEL_JOBS" Image modules && \
    make -s INSTALL_MOD_STRIP=1 modules_install && \
    rm /lib/modules/*/build && install -Dm644 arch/arm64/boot/Image /boot/Image
COPY Kbuild flow.c swap.c swap.h refresh.c share.h /src/
RUN make -s M=/src modules && strip --strip-debug /src/*.ko

FROM base AS network
RUN apk add --no-cache gcc musl-dev linux-headers libevent-dev nftables-dev json-c-dev
COPY --from=stream stream.h stream_abi.h io.c /
COPY --from=blood libstream.a /
COPY network.c network.h datagram.c routes.c /
RUN cc -Os -std=c17 -Wall -Wextra -Werror -s -Wl,--gc-sections /network.c /datagram.c /routes.c /io.c /libstream.a -levent_core -lnftables -ljson-c -o /network
COPY share.c share.h /
RUN cc -Os -std=c17 -Wall -Wextra -Werror -s /share.c -o /share

FROM network AS tasks
RUN apk add --no-cache libseccomp-dev jq libmnl-dev
ADD --checksum=sha256:3320527d4568265ac97a077609b1bfd4cfd0d789eeb9239b7e094b1526675406 https://raw.githubusercontent.com/moby/profiles/8c7b0d245fcc96dcb12ded02e1c2a976933cda90/seccomp/default.json /profile.json

COPY task-filter.c /
RUN cc -O2 -std=c17 -Wall -Wextra -Werror /task-filter.c -lseccomp -o /filter && \
    jq -r '.syscalls[] | select(.action == "SCMP_ACT_ALLOW" and .includes == null and .excludes == null and .args == null) | .names[]' /profile.json | /filter >/task.bpf

COPY tasks.c tasks.h task-network.c /
RUN cc -O2 -std=c17 -Wall -Wextra -Werror -s /tasks.c /task-network.c -ljson-c -lmnl -o /tasks

FROM base AS images
RUN apk add --no-cache go git
ENV GOTOOLCHAIN=local
COPY images/go.mod images/go.sum /src/
RUN cd /src && go mod download
COPY images/ /src/
RUN --mount=type=cache,target=/root/.cache/go-build cd /src && \
    CGO_ENABLED=0 go test . && \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /images . && sha256sum /images && \
    install -d /out/usr/share/licenses/supalight-images && \
    go version -m /images > /out/usr/share/licenses/supalight-images/modules

FROM base AS system
RUN apk add --no-cache --no-scripts docker-engine containerd runc iptables ip6tables nftables kmod e2fsprogs ca-certificates curl jq libevent
ADD --chmod=755 --checksum=sha256:4e5aa1ae3ad2f665f4d33d4305bf371ae7e2e83c7d73335f5e296d6ee34e8fca https://github.com/containers/crun/releases/download/1.32/crun-1.32-linux-arm64-disable-systemd /usr/bin/crun
RUN apk add --no-cache --no-scripts bubblewrap containerd-ctr dnsmasq git json-c libmnl
COPY images/go.mod /images.mod
RUN same=true; for module in github.com/containerd/containerd/v2 go.etcd.io/bbolt; do \
        version=$(awk -v module="$module" '$1 == module { print $2 }' /images.mod); \
        grep -aqF "$(printf '%s\t%s\t' "$module" "$version")" /usr/bin/dockerd || same=false; \
    done; if "$same"; then touch /etc/offline-images; else \
        echo "Docker's containerd or bbolt differs from guest/images/go.mod, so every task will start Docker." >&2; \
    fi; rm /images.mod
COPY --from=kernel /boot/ /boot/
COPY --from=kernel /lib/modules/ /lib/modules/
COPY --from=kernel /src/flow.ko /src/swap.ko /src/refresh.ko /lib/
COPY --from=network /network /sbin/network
COPY --from=network /share /sbin/share
COPY --from=tasks /task.bpf /etc/task.bpf
COPY --from=tasks /tasks /sbin/tasks
COPY --from=images /images /sbin/images
COPY --from=images /out/ /
COPY inittab rosetta.json /etc/
COPY --chmod=755 boot shutdown lease idle task-image task-bridge /sbin/

FROM base AS builder
RUN apk add --no-cache busybox-static e2fsprogs e2fsprogs-extra cpio gzip
COPY --from=system / /system/
COPY --chmod=755 init /early/init
COPY assemble /assemble
RUN sh /assemble

FROM scratch
COPY --from=builder /out/ /
