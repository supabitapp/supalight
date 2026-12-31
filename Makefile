.PHONY: all test smoke app bundle release sources bench app-check app-preview stream

VERSION := $(shell sed -n 's/^ *version: "\(.*\)"$$/\1/p' package.blood)
ENGINE := .build/supalight .build/supalight-vm
GUEST := .build/guest/.ready
APP := .build/Supalight.app
SIGNED := $(APP)/Contents/_CodeSignature/CodeResources
ARCHIVE := supalight-$(VERSION)-arm64.zip
STREAM_BLOOD := $(wildcard stream/*.blood) workspace.blood
STREAM_NATIVE := stream/stream.h stream/stream_abi.h stream/io.c
ZIG := zig-aarch64-macos-0.16.0

all: $(ENGINE) $(GUEST)

test: $(ENGINE) stream
	blood test
	blood check
	blood lint

smoke: all
	./test/smoke

app: $(SIGNED)

bundle: .build/$(ARCHIVE)

release: app .build/sparkle/.ready
	./scripts/release $(ARCHIVE)

sources: $(GUEST)
	python3 scripts/sources.py .build/release/supalight-$(VERSION)-sources.tar
	cd .build/release && shasum -a 256 supalight-$(VERSION)-sources.tar > supalight-$(VERSION)-sources.tar.sha256

bench: all
	./bench/suite

app-check: app
	./test/setup $(APP)
	./test/context $(APP)
	./test/system-links $(APP)
	mkdir -p .build/app-check/MacOS
	ln -sfn ../Supalight.app/Contents/Resources .build/app-check/Resources
	blood build supalight.app.check.main -o .build/app-check/MacOS/check
	./test/app .build/app-check/MacOS/check

app-preview:
	mkdir -p .build/previews
	blood build supalight.app.preview.main -o .build/app-preview
	for screen in containers logs images volumes confirm problem stopped failed empty starting; do for theme in dark light; do \
		.build/app-preview $$screen $$theme --headless-render $(CURDIR)/.build/previews/$$screen-$$theme.png --frames 40 >/dev/null & done; done; wait

stream: .build/stream/check
	$<

.build/supalight: $(wildcard *.blood)
	mkdir -p $(@D)
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: workspace.blood $(wildcard host/* guest/*.h) $(STREAM_BLOOD) $(STREAM_NATIVE)
	mkdir -p $(@D)
	blood build supalight.vm.main -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

$(GUEST): $(wildcard guest/*) .build/linux/network
	mkdir -p $(@D)
	docker buildx build --platform linux/arm64 --build-context programs=.build/linux \
		--output type=local,dest=$(@D)/../export guest
	cd $(@D) && mv ../export/Image ../export/system.ext4 ../export/installed ../export/GPL-2.0 .
	touch $@

.build/linux/network: $(wildcard guest/*.blood) $(STREAM_BLOOD) .build/sysroot/.ready .build/toolchain/ld.lld
	mkdir -p $(@D)
	export BLOOD_MUSL_SYSROOT=$(abspath .build/sysroot) PATH="$(abspath .build/toolchain):$$PATH" && \
		blood build supalight.guest.main --release --target aarch64-linux-musl -o $@.tmp
	mv $@.tmp $@

.build/sysroot/.ready: guest/Dockerfile
	docker buildx build --platform linux/arm64 --target sysroot --output type=local,dest=$(@D) guest
	touch $@

.build/toolchain/ld.lld:
	mkdir -p $(@D)
	curl -fsSL --retry 2 --speed-limit 1000 --speed-time 30 https://ziglang.org/download/0.16.0/$(ZIG).tar.xz -o $(@D)/zig.tar.xz
	echo 'b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489  $(@D)/zig.tar.xz' | shasum -a 256 -c
	tar -xJf $(@D)/zig.tar.xz -C $(@D) --strip-components=1 $(ZIG)/zig
	rm $(@D)/zig.tar.xz
	printf '#!/bin/sh\nexec "$$(dirname "$$0")/zig" ld.lld "$$@"\n' >$@.tmp
	chmod +x $@.tmp
	mv $@.tmp $@

.build/stream/libstream.a: $(STREAM_BLOOD) $(STREAM_NATIVE)
	mkdir -p $(@D)
	cd stream && blood build --release --emit staticlib --emit-header ../$(@D)/stream_abi.h -o ../$@
	cmp $(@D)/stream_abi.h stream/stream_abi.h

.build/stream/check: .build/stream/libstream.a $(wildcard stream/test/*.c stream/test/*.h)
	$(CC) -O2 -std=c17 -Wall -Wextra -Werror -pthread $(wildcard stream/test/*.c) $< -o $@

.build/supalight-app: $(wildcard app/*.blood app/*.m) workspace.blood
	mkdir -p $(@D)
	blood build supalight.app.main --release -o $@.tmp
	mv $@.tmp $@

.build/sparkle/.ready: scripts/sparkle
	./scripts/sparkle
	touch $@

.build/docker-tools/.ready: scripts/docker-tools
	./scripts/docker-tools
	touch $@

$(SIGNED): .build/docker-tools/.ready app/setup app/authorize.applescript app/system-links .build/supalight-app $(ENGINE) $(GUEST) app/Info.plist app/Supalight.icns LICENSE
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources/engine/guest
	sed 's/VERSION/$(VERSION)/' app/Info.plist > $(APP)/Contents/Info.plist
	cp app/Supalight.icns app/setup app/authorize.applescript app/system-links LICENSE $(APP)/Contents/Resources/
	cp -R .build/docker-tools/bin .build/docker-tools/Licenses $(APP)/Contents/Resources/
	ln -s ../engine/supalight $(APP)/Contents/Resources/bin/supalight
	cp .build/supalight-app $(APP)/Contents/MacOS/Supalight
	cp $(ENGINE) $(APP)/Contents/Resources/engine/
	cp -c .build/guest/Image .build/guest/system.ext4 $(APP)/Contents/Resources/engine/guest/
	codesign --force --sign - $(APP)

.build/$(ARCHIVE): $(SIGNED)
	rm -rf $@.tmp .build/unpacked
	ditto -c -k --keepParent $(APP) $@.tmp
	ditto -x -k $@.tmp .build/unpacked
	codesign --verify --strict --deep .build/unpacked/Supalight.app
	codesign --verify --strict .build/unpacked/Supalight.app/Contents/Resources/engine/supalight-vm
	rm -rf .build/unpacked
	mv $@.tmp $@
	cd .build && shasum -a 256 $(ARCHIVE) > $(ARCHIVE).sha256
