.PHONY: all host guest test smoke
all: host guest

host: .build/supalight .build/supalight-vm
.build/supalight: $(wildcard *.blood)
	mkdir -p .build
	blood build -o $@.tmp
	mv $@.tmp $@

.build/supalight-vm: $(wildcard host/* guest/*.h)
	mkdir -p .build
	$(CC) -O2 -std=c17 -Wall -Wextra -fobjc-arc $(wildcard host/*.m) -o $@.tmp \
		-framework CoreFoundation -framework Foundation -framework Virtualization
	codesign --force --sign - --entitlements host/entitlements.plist $@.tmp
	mv $@.tmp $@

guest: .build/guest/.ready
.build/guest/.ready: $(wildcard guest/* guest/jobs/*)
	mkdir -p .build/guest
	docker buildx build --platform linux/arm64 --output type=local,dest=.build/export guest
	mv .build/export/Image .build/export/initrd .build/export/system.ext4 .build/guest/
	touch $@

test: host
	blood test
	blood check
	blood lint

smoke: all
	./test/smoke
