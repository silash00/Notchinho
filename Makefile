APP := build.noindex/Build/Products/Debug/Notchinho.app

RELEASE_APP := build.noindex/Build/Products/Release/Notchinho.app

LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

ADAPTER := Vendor/MediaRemoteAdapter/VERSION

.PHONY: project build run install clean vendor demo

# Builds the Now Playing adapter once (needs cmake).
$(ADAPTER):
	Scripts/build-mediaremote-adapter.sh

vendor:
	Scripts/build-mediaremote-adapter.sh

project: $(ADAPTER)
	xcodegen generate

build: project
	xcodebuild -project Notchinho.xcodeproj -scheme Notchinho -configuration Debug \
		-derivedDataPath build.noindex -allowProvisioningUpdates -quiet build

run: build
	-pkill -x Notchinho
	open $(APP)

# Release build copied to /Applications (use this copy for Launch at login).
install: project
	xcodebuild -project Notchinho.xcodeproj -scheme Notchinho -configuration Release \
		-derivedDataPath build.noindex -allowProvisioningUpdates -quiet build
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
