.PHONY: all host guest test smoke
all: host guest

host: .build/supalight
.build/supalight: main.blood package.blood host/machine.m host/entitlements.plist
	mkdir -p .build
	blood build -o $@.tmp
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

guest: .build/guest/.ready
.build/guest/.ready: $(wildcard guest/*)
	mkdir -p .build/guest
	docker buildx build --platform linux/arm64 --output type=local,dest=.build/export guest
	mv .build/export/Image .build/export/initrd .build/export/system.ext4 .build/guest/
	touch $@

test:
	blood test
	blood check
	blood lint

smoke: all
	./test/smoke
