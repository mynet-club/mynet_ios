.PHONY: all build-lib-host build-lib-ios build-lib-ios-sim build-agent-ios build-agent-ios-sim generate-xcodeproj patch-upstream clean

all: build-lib-ios build-agent-ios

build-lib-host:
	./scripts/build_gnb_ios.sh host

build-lib-ios:
	./scripts/build_gnb_ios.sh iphoneos

build-lib-ios-sim:
	./scripts/build_gnb_ios.sh iphonesimulator

build-agent-ios:
	./scripts/build_agent_ios.sh iphoneos

build-agent-ios-sim:
	./scripts/build_agent_ios.sh iphonesimulator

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
