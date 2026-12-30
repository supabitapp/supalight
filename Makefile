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
