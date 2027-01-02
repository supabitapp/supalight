.DELETE_ON_ERROR:
.PHONY: all guest deps lint test smoke contract app disk release-check release publish sources app-check app-preview
.PHONY: lint-blood lint-native lint-scripts lint-workflows

export MACOSX_DEPLOYMENT_TARGET := 26.0
VERSION := $(shell sed -n 's/^ *version: "\(.*\)"$$/\1/p' package.blood)
ENGINE := .build/supalight .build/supalight-vm
GUEST := .build/guest/.ready
GRAPHICS := .build/graphics/.ready
APP := .build/Supalight.app
SIGNED := $(APP)/Contents/_CodeSignature/CodeResources
ARCHIVE := supalight-$(VERSION)-arm64.zip
SOURCES := supalight-$(VERSION)-sources.tar
WORKSPACE := workspace.blood package.lock Makefile
WARNINGS := -std=c17 -Wall -Wextra -Werror
SCREENS := containers info logs terminal files stats project combined images image history run volumes volume networks storage settings confirm problem stopped failed empty starting
SWIFT = xcrun swiftc -O -wmo -swift-version 6 -warnings-as-errors -module-name Supalight -target arm64-apple-macos$(MACOSX_DEPLOYMENT_TARGET) \
	-I .build/ghostty/include -import-objc-header mac/Bridge.h -Xcc -I.build/app
MAC = $(filter-out mac/Main.swift,$(wildcard mac/*.swift mac/Terminal/*.swift)) mac/Bridge.h .build/app/Screen.swift .build/app/libcore.a \
	$(patsubst mac/%.m,.build/app/%.o,$(wildcard mac/*.m)) .build/ghostty/libghostty-vt.a Makefile
SCRIPTS = $(shell find app scripts test -type f -exec grep -El '^\#!.*/(ba)?sh$$' {} +)
ifeq ($(shell uname -s),Darwin)
ZIG := zig-aarch64-macos-0.16.0
LINKER := .build/toolchain/ld.lld
endif

all: $(ENGINE) $(GUEST) $(GRAPHICS)

guest: $(GUEST)

deps:
	blood pkg fetch

lint: lint-blood lint-native lint-scripts lint-workflows

lint-blood: deps
	@report=$$(blood --frozen lint --dead 2>&1); result=$$?; printf '%s\n' "$$report"; \
		test $$result -eq 0 && printf '%s\n' "$$report" | grep -Fxq 'ok: 0 lint findings'

lint-native:
	$(CC) $(WARNINGS) -fsyntax-only -fobjc-arc host/*.m mac/*.m

lint-scripts:
	mise exec -- shellcheck --severity=warning $(SCRIPTS)
	mise exec -- shellcheck --severity=warning --shell=busybox guest/boot guest/idle guest/lease guest/shutdown
	mise exec -- ruff check scripts test

lint-workflows:
	mise exec -- arbitre --shellcheck=shellcheck .github/workflows/*.yml

test: lint $(ENGINE) .build/supalight-app .build/app/screens .build/app/fixtures/.ready .build/app/terminal
	.build/app/screens .build/app/fixtures
	.build/app/terminal
	blood --frozen check
	blood --frozen test

smoke: all
	./test/smoke

contract: all .build/docker-tools/.ready
	python3 test/contract.py $(SUITE)

app: $(SIGNED)

disk: .build/$(ARCHIVE:.zip=.dmg)

release-check: test app-check contract
	SUPALIGHT_BIN="$(CURDIR)/$(APP)/Contents/Resources/engine/supalight" ./test/smoke

release:
	./scripts/release $(ARCHIVE) $(SOURCES)

publish:
	./scripts/publish $(VERSION) $(ARCHIVE) $(SOURCES)

sources: $(GUEST)
	python3 scripts/sources.py .build/release/$(SOURCES)
	cd .build/release && shasum -a 256 $(SOURCES) > $(SOURCES).sha256

app-check: app .build/app/live .build/app/launch
	./test/setup $(APP)
	./test/context $(APP)
	./test/system-links $(APP)
	mkdir -p .build/app-check/MacOS
	ln -sfn ../Supalight.app/Contents/Resources .build/app-check/Resources
	rm -f .build/app-check/MacOS/check
	blood build supalight.app.check.main -o .build/app-check/MacOS/check
	ln -f .build/app/live .build/app/launch .build/app-check/MacOS/
	./test/app $(addprefix .build/app-check/MacOS/,launch live check)

app-preview: .build/app/screens .build/app/fixtures/.ready
	mkdir -p .build/previews
	.build/app/screens .build/app/fixtures .build/previews

.build/app/fixtures/.ready: .build/app/preview
	rm -rf $(@D)
	mkdir -p $(@D)
	for screen in $(SCREENS); do $< $$screen > $(@D)/$$screen.json || exit 1; done
	touch $@

.build/supalight: $(wildcard *.blood) $(WORKSPACE)
	mkdir -p $(@D)
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: $(wildcard host/* vmm/*.blood guest/*.h) $(WORKSPACE)
	mkdir -p $(@D)
	blood build supalight.vm.main --release -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

$(GUEST): $(filter-out guest/fex,$(wildcard guest/*)) .build/linux/network .build/fex/fex
	mkdir -p $(@D)
	docker buildx build --platform linux/arm64 --build-context programs=.build/linux --build-context fex=.build/fex \
		--output type=local,dest=$(@D)/../export guest
	cd $(@D) && mv ../export/Image ../export/system.erofs ../export/installed ../export/GPL-2.0 .
	touch $@

.build/linux/network: $(wildcard guest/*.blood) $(WORKSPACE) .build/sysroot/.ready $(LINKER) | deps
	mkdir -p $(@D)
	export BLOOD_MUSL_SYSROOT=$(abspath .build/sysroot) PATH="$(abspath .build/toolchain):$$PATH" && \
		blood --frozen build supalight.guest.main --release --target aarch64-linux-musl -o $@.tmp
	mv $@.tmp $@

.build/fex/fex: $(wildcard guest/fex/* guest/fex/patches/*)
	docker buildx build --platform linux/arm64 --output type=local,dest=$(@D) guest/fex
	touch $@

.build/ghostty/libghostty-vt.a: .build/ghostty/.ready

$(GRAPHICS): $(wildcard graphics/*)
	./graphics/build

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

.build/app/libcore.a: $(wildcard app/*.blood) $(WORKSPACE)
	mkdir -p $(@D)
	blood build supalight.app --release --emit staticlib --emit-header $(@D)/core.h -o $@.tmp
	mv $@.tmp $@

.build/app/Screen.swift: app/screen.blood scripts/screen-types
	mkdir -p $(@D)
	python3 scripts/screen-types $< > $@.tmp
	mv $@.tmp $@

.build/app/%.o: mac/%.m Makefile
	mkdir -p $(@D)
	$(CC) $(WARNINGS) -O2 -fobjc-arc -c $< -o $@

.build/supalight-app: mac/Main.swift $(MAC)
	$(SWIFT) $(filter %.swift %.a %.o,$^) -o $@

.build/app/screens .build/app/live .build/app/launch: .build/app/%: test/%/main.swift $(MAC)
	$(SWIFT) $(filter %.swift %.a %.o,$^) -o $@

.build/app/terminal: test/terminal/main.swift $(wildcard mac/Terminal/*.swift) .build/ghostty/.ready Makefile
	mkdir -p $(@D)
	$(SWIFT) $(filter %.swift,$^) .build/ghostty/libghostty-vt.a -o $@

.build/app/preview: $(wildcard app/*.blood) $(WORKSPACE)
	mkdir -p $(@D)
	blood build supalight.app.preview.main -o $@

.build/ghostty/.ready: scripts/ghostty
	mkdir -p .build
	./scripts/ghostty
	touch $@

.build/sparkle/.ready: scripts/sparkle
	./scripts/sparkle
	touch $@

.build/docker-tools/.ready: scripts/docker-tools
	./scripts/docker-tools
	touch $@

$(SIGNED): .build/docker-tools/.ready app/setup app/authorize.applescript app/system-links .build/supalight-app $(ENGINE) $(GUEST) $(GRAPHICS) app/Info.plist app/Supalight.icns LICENSE
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources/engine/guest $(APP)/Contents/Resources/engine/graphics
	sed 's/VERSION/$(VERSION)/' app/Info.plist > $(APP)/Contents/Info.plist
	cp app/Supalight.icns app/setup app/authorize.applescript app/system-links LICENSE $(APP)/Contents/Resources/
	cp -R .build/docker-tools/bin .build/docker-tools/Licenses $(APP)/Contents/Resources/
	ln -s ../engine/supalight $(APP)/Contents/Resources/bin/supalight
	cp .build/supalight-app $(APP)/Contents/MacOS/Supalight
	cp $(ENGINE) $(APP)/Contents/Resources/engine/
	cp -c .build/guest/Image .build/guest/system.erofs $(APP)/Contents/Resources/engine/guest/
	cp $(addprefix .build/graphics/,virgl_render_server libMoltenVK.dylib abilities) $(APP)/Contents/Resources/engine/graphics/
	cp .build/graphics/graphics-licences.txt $(APP)/Contents/Resources/Licenses/Graphics.txt
	cp .build/ghostty/licences.txt $(APP)/Contents/Resources/Licenses/Ghostty.txt
	codesign --force --sign - $(addprefix $(APP)/Contents/Resources/engine/graphics/,virgl_render_server libMoltenVK.dylib)
	codesign --force --sign - $(APP)

.build/$(ARCHIVE:.zip=.dmg): $(SIGNED) scripts/disk-image $(wildcard app/disk/*)
	./scripts/disk-image $(APP) $@
