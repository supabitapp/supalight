.PHONY: all host guest test smoke bench
STREAM_BLOOD := $(wildcard stream/*.blood) workspace.blood
STREAM_NATIVE := stream/stream.h stream/stream_abi.h stream/io.c
all: host guest

host: .build/supalight .build/supalight-vm
.build/supalight: $(wildcard *.blood)
	mkdir -p .build
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: workspace.blood $(wildcard host/* guest/*.h) $(STREAM_BLOOD) $(STREAM_NATIVE)
	mkdir -p .build
	blood build supalight.vm.main -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

guest: .build/guest/.ready
.build/guest/.ready: $(wildcard guest/*) .build/stream/linux/libstream.a $(STREAM_NATIVE) .build/linux/network
	mkdir -p $(@D)
	docker buildx build --platform linux/arm64 --build-context stream=stream --build-context blood=.build/stream/linux \
		--build-context programs=.build/linux --output type=local,dest=$(@D)/../export guest
	cd $(@D) && mv ../export/Image ../export/system.ext4 .
	touch $@

test: host
	blood test
	blood check
	blood lint

smoke: all
	./test/smoke

bench: all
	./bench/suite $(SUITE)

.PHONY: stream stream-linux stream-guest
STREAM_HARNESS := $(STREAM_NATIVE) $(wildcard stream/test/*.c stream/test/*.h)
STREAM_ARCHIVE = cd stream && blood build --release --emit staticlib --emit-header ../$(@D)/stream_abi.h -o ../$@
STREAM_HEADER = cmp $(@D)/stream_abi.h stream/stream_abi.h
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

.build/toolchain/ld.lld: .build/toolchain/llvm-ar
	printf '#!/bin/sh\nexec "$$(dirname "$$0")/zig" ld.lld "$$@"\n' >$@.tmp
	chmod +x $@.tmp
	mv $@.tmp $@

.build/sysroot/.ready: guest/Dockerfile
	docker buildx build --platform linux/arm64 --target sysroot --output type=local,dest=$(@D) guest
	touch $@

.build/linux/network: $(wildcard guest/*.blood) workspace.blood .build/sysroot/.ready .build/toolchain/ld.lld
	mkdir -p $(@D)
	export BLOOD_MUSL_SYSROOT=$(abspath .build/sysroot) PATH="$(abspath .build/toolchain):$$PATH" && \
		blood build supalight.guest.main --release --target aarch64-linux-musl -o $@.tmp
	mv $@.tmp $@

.build/stream/macos/libstream.a: $(STREAM_BLOOD) $(STREAM_NATIVE)
	mkdir -p $(@D)
	$(STREAM_ARCHIVE)
	$(STREAM_HEADER)

.build/stream/linux/libstream.a: $(STREAM_BLOOD) $(STREAM_NATIVE) .build/toolchain/llvm-ar
	mkdir -p $(@D)
	export BLOOD_LLVM_BIN=$(abspath .build/toolchain) && $(STREAM_ARCHIVE) --target aarch64-linux-musl
	$(STREAM_HEADER)

.build/stream/macos/check: .build/stream/macos/libstream.a $(STREAM_HARNESS)
	$(CC) -O2 -std=c17 -Wall -Wextra -Werror -pthread $(wildcard stream/test/*.c) $< -o $@

.build/stream/linux/check: .build/stream/linux/libstream.a $(STREAM_HARNESS) stream/Dockerfile
	docker buildx build --platform linux/arm64 --build-context blood=$(@D) --output type=local,dest=$(@D)/export stream
	mv $(@D)/export/check.txt $(@D)/check.txt
	mv $(@D)/export/check $@
	touch $@

stream: .build/stream/macos/check
	$<

stream-linux: .build/stream/linux/check
	cat $<.txt

stream-guest: .build/stream/linux/check all
	./stream/test/guest

test: stream

VERSION := $(shell sed -n 's/^ *version: "\(.*\)"$$/\1/p' package.blood)

APP := .build/Supalight.app
.PHONY: app
app: $(APP)/Contents/_CodeSignature/CodeResources
.build/supalight-app: $(wildcard app/*.blood) workspace.blood
	mkdir -p .build
	blood build supalight.app.main --release -o $@.tmp
	mv $@.tmp $@
$(APP)/Contents/_CodeSignature/CodeResources: .build/supalight-app .build/supalight .build/supalight-vm .build/guest/.ready app/Info.plist app/Supalight.icns
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources/engine/guest
	sed 's/VERSION/$(VERSION)/' app/Info.plist > $(APP)/Contents/Info.plist
	cp app/Supalight.icns $(APP)/Contents/Resources/
	cp .build/supalight-app $(APP)/Contents/MacOS/Supalight
	cp .build/supalight .build/supalight-vm $(APP)/Contents/Resources/engine/
	cp -c .build/guest/Image .build/guest/system.ext4 $(APP)/Contents/Resources/engine/guest/
	codesign --force --sign - $(APP)

.PHONY: app-preview
app-preview:
	mkdir -p .build/previews
	blood build supalight.app.preview.main -o .build/app-preview
	for screen in containers logs images volumes confirm problem stopped failed empty starting; do for theme in dark light; do \
		.build/app-preview $$screen $$theme --headless-render $(CURDIR)/.build/previews/$$screen-$$theme.png --frames 40 >/dev/null & done; done; wait

.PHONY: app-check
app-check: app
	mkdir -p .build/app-check/MacOS
	ln -sfn ../Supalight.app/Contents/Resources .build/app-check/Resources
	blood build supalight.app.check.main -o .build/app-check/MacOS/check
	./test/app .build/app-check/MacOS/check

ARCHIVE := supalight-$(VERSION)-arm64.zip

.PHONY: bundle
bundle: .build/$(ARCHIVE)
.build/$(ARCHIVE): $(APP)/Contents/_CodeSignature/CodeResources
	rm -rf $@.tmp .build/unpacked
	ditto -c -k --keepParent $(APP) $@.tmp
	ditto -x -k $@.tmp .build/unpacked
	codesign --verify --strict --deep .build/unpacked/Supalight.app
	codesign --verify --strict .build/unpacked/Supalight.app/Contents/Resources/engine/supalight-vm
	rm -rf .build/unpacked
	mv $@.tmp $@
	cd .build && shasum -a 256 $(ARCHIVE) > $(ARCHIVE).sha256
