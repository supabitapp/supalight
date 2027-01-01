.DELETE_ON_ERROR:
.PHONY: all guest deps lint test sanitize smoke app bundle release-check release publish sources app-check app-preview stream
.PHONY: lint-blood lint-native lint-scripts lint-workflows

export MACOSX_DEPLOYMENT_TARGET := 26.0
VERSION := $(shell sed -n 's/^ *version: "\(.*\)"$$/\1/p' package.blood)
ENGINE := .build/supalight .build/supalight-vm
GUEST := .build/guest/.ready
APP := .build/Supalight.app
SIGNED := $(APP)/Contents/_CodeSignature/CodeResources
ARCHIVE := supalight-$(VERSION)-arm64.zip
SOURCES := supalight-$(VERSION)-sources.tar
WORKSPACE := workspace.blood package.lock Makefile
STREAM_BLOOD := $(wildcard stream/*.blood) $(WORKSPACE)
STREAM_NATIVE := stream/stream.h stream/stream_abi.h stream/io.c
STREAM_TEST := $(wildcard stream/test/*.c)
WARNINGS := -std=c17 -Wall -Wextra -Werror
SCRIPTS = $(shell find app scripts test -type f -exec grep -El '^\#!.*/(ba)?sh$$' {} +)
ifeq ($(shell uname -s),Darwin)
ZIG := zig-aarch64-macos-0.16.0
LINKER := .build/toolchain/ld.lld
endif

all: $(ENGINE) $(GUEST)

guest: $(GUEST)

deps:
	blood pkg fetch

lint: lint-blood lint-native lint-scripts lint-workflows

lint-blood: deps
	@report=$$(blood --frozen lint --dead 2>&1); result=$$?; printf '%s\n' "$$report"; \
		test $$result -eq 0 && printf '%s\n' "$$report" | grep -Fxq 'ok: 0 lint findings'

lint-native:
	$(CC) $(WARNINGS) -fsyntax-only -fobjc-arc host/*.m app/*.m
	$(CC) $(WARNINGS) -fsyntax-only stream/*.c $(STREAM_TEST)

lint-scripts:
	mise exec -- shellcheck --severity=warning $(SCRIPTS)
	mise exec -- shellcheck --severity=warning --shell=busybox guest/boot guest/idle guest/lease guest/shutdown
	mise exec -- ruff check scripts test

lint-workflows:
	mise exec -- arbitre --shellcheck=shellcheck .github/workflows/*.yml

test: lint $(ENGINE) .build/supalight-app stream sanitize
	blood --frozen pkg fetch
	blood --frozen check
	blood --frozen test

sanitize: .build/stream/check-asan .build/stream/check-ubsan
	.build/stream/check-asan
	UBSAN_OPTIONS=halt_on_error=1 .build/stream/check-ubsan

smoke: all
	./test/smoke

.PHONY: compat contract disk
compat: all .build/docker-tools/.ready
	python3 test/compat.py $(SUITE)

contract: all .build/docker-tools/.ready
	python3 test/contract.py $(SUITE)

app: $(SIGNED)

bundle: .build/$(ARCHIVE)

disk: .build/$(ARCHIVE:.zip=.dmg)

release-check: test app-check
	SUPALIGHT_BIN="$(CURDIR)/$(APP)/Contents/Resources/engine/supalight" ./test/smoke

release:
	./scripts/release $(ARCHIVE) $(SOURCES)

publish:
	./scripts/publish $(VERSION) $(ARCHIVE) $(SOURCES)

sources: $(GUEST)
	python3 scripts/sources.py .build/release/$(SOURCES)
	cd .build/release && shasum -a 256 $(SOURCES) > $(SOURCES).sha256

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
	@for theme in dark light; do \
		jobs=""; \
		for screen in containers info logs terminal files stats project combined images image history run volumes volume networks storage settings confirm problem stopped failed empty starting; do \
			.build/app-preview $$screen $$theme --headless-render "$(CURDIR)/.build/previews/$$screen-$$theme.png" --frames 40 >/dev/null & \
			jobs="$$jobs $$!"; \
		done; \
		for job in $$jobs; do wait $$job || exit 1; done; \
	done

stream: .build/stream/check
	$<

.build/supalight: $(wildcard *.blood) $(WORKSPACE)
	mkdir -p $(@D)
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: $(wildcard host/* guest/*.h) $(STREAM_BLOOD) $(STREAM_NATIVE)
	mkdir -p $(@D)
	blood build supalight.vm.main -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

$(GUEST): $(wildcard guest/*) .build/linux/network
	mkdir -p $(@D)
	docker buildx build --platform linux/arm64 --build-context programs=.build/linux \
		--output type=local,dest=$(@D)/../export guest
	cd $(@D) && mv ../export/Image ../export/system.erofs ../export/installed ../export/GPL-2.0 .
	touch $@

.build/linux/network: $(wildcard guest/*.blood) $(STREAM_BLOOD) .build/sysroot/.ready $(LINKER) | deps
	mkdir -p $(@D)
	export BLOOD_MUSL_SYSROOT=$(abspath .build/sysroot) PATH="$(abspath .build/toolchain):$$PATH" && \
		blood --frozen build supalight.guest.main --release --target aarch64-linux-musl -o $@.tmp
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

.build/stream/check: .build/stream/libstream.a $(STREAM_TEST) $(wildcard stream/test/*.h)
	$(CC) -O2 $(WARNINGS) -pthread $(STREAM_TEST) $< -o $@

.build/stream/check-%: $(STREAM_BLOOD) $(STREAM_NATIVE) $(STREAM_TEST) $(wildcard stream/test/*.h)
	mkdir -p $(@D)
	cd stream && blood --frozen build --release --$* --emit staticlib -o ../$(@D)/libstream-$*.a
	$(CC) -O1 -g $(WARNINGS) -pthread -fsanitize=address,undefined -fno-sanitize-recover=all $(STREAM_TEST) $(@D)/libstream-$*.a -o $@

.build/supalight-app: $(wildcard app/*.blood app/*.m) $(WORKSPACE)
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
	cp -c .build/guest/Image .build/guest/system.erofs $(APP)/Contents/Resources/engine/guest/
	codesign --force --sign - $(APP)

.build/$(ARCHIVE:.zip=.dmg): $(SIGNED) scripts/disk-image $(wildcard app/disk/*)
	./scripts/disk-image $(APP) $@

.build/$(ARCHIVE): $(SIGNED)
	rm -rf $@.tmp .build/unpacked
	ditto -c -k --keepParent $(APP) $@.tmp
	ditto -x -k $@.tmp .build/unpacked
	codesign --verify --strict --deep .build/unpacked/Supalight.app
	codesign --verify --strict .build/unpacked/Supalight.app/Contents/Resources/engine/supalight-vm
	rm -rf .build/unpacked
	mv $@.tmp $@
	cd .build && shasum -a 256 $(ARCHIVE) > $(ARCHIVE).sha256
