CONFIGURATION ?= Debug
PRODUCTS := $(CURDIR)/build/Build/Products/$(CONFIGURATION)

.PHONY: macos run
macos:
	xcodebuild -project Mailflare.xcodeproj -scheme Mailflare \
		-configuration "$(CONFIGURATION)" -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath "$(CURDIR)/build" build

run: macos
	open "$(PRODUCTS)/Mailflare Blood.app"

.PHONY: blood-sources
blood-sources:
	@printf '$$(SRCROOT)/%s\n' $(sort $(wildcard *.blood)) > scripts/BloodSources.xcfilelist
