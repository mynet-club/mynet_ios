.PHONY: all build-lib-host build-lib-ios generate-xcodeproj patch-upstream clean

all: build-lib-ios

build-lib-host:
	./scripts/build_gnb_ios.sh host

build-lib-ios:
	./scripts/build_gnb_ios.sh iphoneos

generate-xcodeproj:
	cd gnb_ios && xcodegen generate

patch-upstream:
	mkdir -p dist
	@if [ -d third_party/opengnb/.git ]; then \
		git -C third_party/opengnb diff > patches/opengnb_ios_driver.patch; \
	fi
	cp patches/opengnb_ios_driver.patch dist/opengnb_ios_driver.patch
	@echo "Patch ready at patches/opengnb_ios_driver.patch"

clean:
	rm -rf build dist gnb_ios/gnb_ios.xcodeproj
