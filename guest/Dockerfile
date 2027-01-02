FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

FROM base AS kernel
RUN apk add --no-cache build-base bc bison flex perl coreutils findutils openssl openssl-dev elfutils-dev linux-headers kmod xz gmp-dev mpfr-dev mpc1-dev
ADD --checksum=sha256:8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.11.tar.xz /linux.tar.xz
WORKDIR /linux
COPY kernel.config virtiofs-open.patch virtiofs-cache.patch virtiofs-mac.patch virtiofs-sync.patch virtiofs-sync-decline.patch virtiofs-server.patch virtiofs-held.patch intel-memory-order.patch sme-stop.patch /
ENV KBUILD_BUILD_TIMESTAMP="2026-12-23 00:00:00 UTC" KBUILD_BUILD_USER=supalight KBUILD_BUILD_HOST=builder KBUILD_BUILD_VERSION=1 SOURCE_DATE_EPOCH=1797984000 KCFLAGS=-frandom-seed=1797984000
RUN tar -xJf /linux.tar.xz --strip-components=1 && \
    patch -p1 < /virtiofs-open.patch && patch -p1 < /virtiofs-cache.patch && patch -p1 < /virtiofs-mac.patch && \
    patch -p1 < /virtiofs-sync.patch && patch -p1 < /virtiofs-sync-decline.patch && patch -p1 < /virtiofs-server.patch && patch -p1 < /virtiofs-held.patch && \
    patch -p1 < /intel-memory-order.patch && patch -p1 < /sme-stop.patch && \
    cp /kernel.config .config && make -s olddefconfig && \
    grep -Fxf /kernel.config .config | diff -u /kernel.config - && \
    make -s -j7 Image modules && \
    make -s INSTALL_MOD_STRIP=1 modules_install && rm /lib/modules/*/build
COPY Kbuild flow.c refresh.c share.h /src/
RUN make -s M=/src modules && strip --strip-debug /src/*.ko

FROM base AS musl
RUN apk add --no-cache gcc musl-dev && mkdir -p /out/usr/lib/aarch64-linux-musl && cd /usr/lib/gcc/*/* && \
    cp /usr/lib/crt1.o /usr/lib/crti.o /usr/lib/crtn.o /usr/lib/libc.a /usr/lib/libm.a \
        crtbeginT.o crtend.o libgcc.a libgcc_eh.a /out/usr/lib/aarch64-linux-musl/

FROM scratch AS sysroot
COPY --from=musl /out/ /

FROM base AS system
RUN apk add --no-cache --no-scripts docker-engine containerd runc iptables ip6tables nftables kmod e2fsprogs curl jq dnsmasq git procps-ng && \
    ln -s network /sbin/share && mkdir /Users /Volumes /private /var/folders && \
    ln -s /private/var/db /var/db && ln -s /private/etc/localtime /etc/localtime
ADD --chmod=755 --checksum=sha256:4e5aa1ae3ad2f665f4d33d4305bf371ae7e2e83c7d73335f5e296d6ee34e8fca https://github.com/containers/crun/releases/download/1.32/crun-1.32-linux-arm64-disable-systemd /usr/bin/crun
# The Docker CLI looks for these words, in lower case, to choose exit code 126 or 127. Each pair has one length.
RUN swap() { [ "${#1}" = "${#2}" ] && grep -qF "$1" /usr/bin/crun && sed -i "s/$1/$2/g" /usr/bin/crun; } && \
    swap 'No such file or directory' 'no such file or directory' && \
    swap 'Permission denied' 'permission denied' && \
    swap 'the path `%s` exists but it is not executable' 'the path `%s` cannot start: permission denied' && \
    swap 'the path `%s` is not a regular file' "can't start \`%s\`: permission denied" && \
    crun --version
COPY --from=kernel /lib/modules/ /lib/modules/
COPY --from=kernel /src/flow.ko /src/refresh.ko /lib/
COPY --from=programs --chmod=755 network /sbin/network
COPY --from=fex --chmod=755 fex /usr/bin/fex
COPY inittab /etc/
COPY containerd.toml /etc/docker/containerd.d/
COPY --chmod=755 boot shutdown lease idle /sbin/

FROM system AS builder
RUN apk add --no-cache erofs-utils
COPY --from=system / /system/
COPY --from=kernel /linux/arch/arm64/boot/Image /out/Image
COPY --from=system /lib/apk/db/installed /out/installed
COPY --from=kernel /linux/LICENSES/preferred/GPL-2.0 /out/GPL-2.0
RUN ln -sf /run/resolv.conf /system/etc/resolv.conf && \
    printf '127.0.0.1\tlocalhost localhost.localdomain\n::1\tip6-localhost ip6-loopback\n' >/system/etc/hosts && \
    mkfs.erofs --quiet -zlz4hc,12 -C16384 /out/system.erofs /system

FROM scratch
COPY --from=builder /out/ /
