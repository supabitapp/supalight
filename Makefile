.PHONY: all host guest test smoke
all: host guest

host: .build/supalight .build/supalight-vm
.build/supalight: $(wildcard *.blood)
	mkdir -p .build
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: workspace.blood $(wildcard host/* guest/*.h)
	mkdir -p .build
	blood build supalight.vm.main -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

guest: .build/guest/.ready
.build/guest/.ready: $(wildcard guest/* guest/images/*)
	mkdir -p $(@D)
	docker buildx build --platform linux/arm64 --output type=local,dest=$(@D)/../export guest
	cd $(@D) && mv ../export/Image ../export/initrd ../export/system.ext4 .
	touch $@

test: host
	blood test
	blood check
	blood lint

smoke: all
	./test/smoke

.PHONY: stream stream-linux stream-guest
STREAM_BLOOD := $(wildcard stream/*.blood)
STREAM_HARNESS := $(wildcard stream/*.c stream/*.h stream/test/*.c stream/test/*.h) guest/stream.h
STREAM_ARCHIVE = cd stream && blood build --release --emit staticlib --emit-header ../$(@D)/stream_abi.h -o ../$@
ZIG := zig-aarch64-macos-0.16.0

.build/toolchain/llvm-ar:
	mkdir -p $(@D)
	curl -fsSL https://ziglang.org/download/0.16.0/$(ZIG).tar.xz -o $(@D)/zig.tar.xz
	echo 'b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489  $(@D)/zig.tar.xz' | shasum -a 256 -c
	tar -xJf $(@D)/zig.tar.xz -C $(@D) --strip-components=1 $(ZIG)/zig
	rm $(@D)/zig.tar.xz
	printf '#!/bin/sh\nexec "$$(dirname "$$0")/zig" ar "$$@"\n' >$@.tmp
	chmod +x $@.tmp
	mv $@.tmp $@

.build/stream/macos/libstream.a: $(STREAM_BLOOD)
	mkdir -p $(@D)
	$(STREAM_ARCHIVE)

.build/stream/linux/libstream.a: $(STREAM_BLOOD) .build/toolchain/llvm-ar
	mkdir -p $(@D)
	export BLOOD_LLVM_BIN=$(abspath .build/toolchain) && $(STREAM_ARCHIVE) --target aarch64-linux-musl

.build/stream/macos/check: .build/stream/macos/libstream.a $(STREAM_HARNESS)
	$(CC) -O2 -std=c17 -Wall -Wextra -Werror -pthread -I$(@D) $(wildcard stream/test/*.c) $< -o $@

.build/stream/linux/check: .build/stream/linux/libstream.a $(STREAM_HARNESS) stream/Dockerfile
	docker buildx build --platform linux/arm64 --build-context blood=$(@D) --build-context guest=guest \
		--output type=local,dest=$(@D)/export stream
	mv $(@D)/export/check.txt $(@D)/check.txt
	mv $(@D)/export/check $@
	touch $@

stream: .build/stream/macos/check
	cd stream && blood test && blood check && blood lint
	$<

stream-linux: .build/stream/linux/check
	cat $<.txt

stream-guest: .build/stream/linux/check all
	./stream/test/guest

test: stream
