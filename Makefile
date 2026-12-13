APP := build.noindex/Build/Products/Debug/Notchinho.app

RELEASE_APP := build.noindex/Build/Products/Release/Notchinho.app

TEST_RESULTS := build.noindex/TestResults.xcresult

LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

ADAPTER := Vendor/MediaRemoteAdapter/VERSION

# An explicit destination avoids xcodebuild's "multiple matching destinations" warning.
XCODEBUILD := xcodebuild -project Notchinho.xcodeproj -scheme Notchinho \
	-destination "platform=macOS,arch=$(shell uname -m)" -derivedDataPath build.noindex -allowProvisioningUpdates -quiet

.PHONY: project build test run install clean vendor demo

# Builds the Now Playing adapter (needs cmake). Rebuilt when the script changes (new tag,
# commit or flags); after changing the deployment target in project.yml, run `make vendor`.
$(ADAPTER): Scripts/build-mediaremote-adapter.sh
	Scripts/build-mediaremote-adapter.sh

vendor:
	Scripts/build-mediaremote-adapter.sh

project: $(ADAPTER)
	xcodegen generate

build: project
	$(XCODEBUILD) -configuration Debug build

# Unit and integration tests (Swift Testing). Never touches the real socket or ~/.claude.
# -quiet hides which expectation failed, so the failures are printed from the result bundle.
test: project
	@rm -rf $(TEST_RESULTS)
	@$(XCODEBUILD) -configuration Debug -resultBundlePath $(TEST_RESULTS) test || { \
		xcrun xcresulttool get test-results summary --path $(TEST_RESULTS) | sed -n '/"testFailures"/,/^  \]/p'; \
		exit 1; }
	@xcrun xcresulttool get test-results summary --path $(TEST_RESULTS) | grep -E '^  "(passedTests|failedTests|skippedTests)"'

run: build
	-pkill -x Notchinho
	open $(APP)

# Release build copied to /Applications (use this copy for Launch at login).
install: project
	$(XCODEBUILD) -configuration Release build
	-pkill -x Notchinho
	rm -rf /Applications/Notchinho.app
	cp -R $(RELEASE_APP) /Applications/
	@# Build copies inside the project would otherwise show up as extra apps in
	@# Launchpad / Spotlight; keep only the installed one registered.
	-$(LSREGISTER) -u $(RELEASE_APP) 2>/dev/null
	-$(LSREGISTER) -u $(APP) 2>/dev/null
	$(LSREGISTER) -f /Applications/Notchinho.app
	open /Applications/Notchinho.app

clean:
	rm -rf build build.noindex Notchinho.xcodeproj

# README screenshots in docs/images, rendered with made-up data.
demo: build
	$(APP)/Contents/MacOS/Notchinho --demo "$(CURDIR)/docs/images" \
		-apps.favorites '("com.googlecode.iterm2","com.microsoft.VSCode","com.apple.Safari","com.apple.Music","com.apple.finder")'
	-$(LSREGISTER) -u $(APP) 2>/dev/null
