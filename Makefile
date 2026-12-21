SCHEME = Runner
PROJECT = Runner.xcodeproj
BUNDLE_ID = com.wycstudios.runner.ios
BUILD_DEST = generic/platform=iOS Simulator
# The newest installed iPhone Pro simulator; select another with SIM.
SIM ?= ${shell xcrun simctl list devices available | sed -nE 's/^ +(iPhone [0-9]+ Pro) \(.*/\1/p' | tail -1}
# Project-local DerivedData, so each worktree builds on its own and CLI checks
# stay out of the cache the Xcode IDE uses. `./build` is gitignored.
DERIVED_DATA = ./build
PRODUCTS = $(DERIVED_DATA)/Build/Products
REACHABLE_IPHONE = xcrun devicectl list devices --json-output - 2>/dev/null | python3 -c 'import json,sys; ds=json.load(sys.stdin).get("result",{}).get("devices",[]); match=[d["identifier"] for d in ds if (d.get("properties",{}).get("hardware") or d.get("hardwareProperties",{})).get("deviceType")=="iPhone" and (d.get("properties",{}).get("hardware") or d.get("hardwareProperties",{})).get("reality","physical")=="physical" and (d.get("properties",{}).get("connection") or d.get("connectionProperties",{})).get("pairingState")=="paired" and ((d.get("properties",{}).get("connection") or d.get("connectionProperties",{})).get("state") or (d.get("properties",{}).get("connection") or d.get("connectionProperties",{})).get("tunnelState"))!="unavailable"]; print(match[0]) if match else None'

# pipefail keeps xcodebuild's exit status when its output is filtered by grep.
SHELL := /bin/bash -e -o pipefail

.PHONY: project build test release archive upload sim device xcode clean

project:
	xcodegen generate --quiet

# Compile check only; `make sim` and `make device` also run the result.
build: project
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -destination '$(BUILD_DEST)' \
		-derivedDataPath $(DERIVED_DATA) build 2>&1 | grep -E "error:|warning:|BUILD"

# Release compile check; `make upload` archives and uploads.
release: project
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -destination '$(BUILD_DEST)' \
		-derivedDataPath $(DERIVED_DATA) build 2>&1 | grep -E "error:|warning:|BUILD"

# Archives a clean, pushed main, uploads it to App Store Connect and tags it ios/<version>-<build>.
# The build number is the last tag's plus one; override with BUILD=N.
upload:
	scripts/upload.sh

# The upload's Release archive alone, from any checkout state, with no upload or tag.
archive:
	ARCHIVE_ONLY=1 scripts/upload.sh

# Builds this checkout, replaces the app on the simulator and launches it.
# Pass launch arguments with ARGS, such as ARGS='--service-origin http://localhost:7777' for a local Hub.
sim: build
	xcrun simctl bootstatus '$(SIM)' -b > /dev/null
	open -a Simulator 2>/dev/null || open -b com.apple.dt.Devices
	xcrun simctl install '$(SIM)' $(PRODUCTS)/Debug-iphonesimulator/Runner.app
	xcrun simctl launch --terminate-running-process '$(SIM)' $(BUNDLE_ID) $(ARGS)

# Builds this checkout, installs it on a reachable iPhone and launches it.
# Select a phone with DEVICE=<name or id>; CONSOLE=1 stays attached and prints the app's output.
device: project
	@id='$(DEVICE)'; [ -n "$$id" ] || id=$$($(REACHABLE_IPHONE) || true); \
	if [ -z "$$id" ]; then echo "No reachable iPhone. Connect and unlock it, or set DEVICE (see xcrun devicectl list devices)." >&2; exit 1; fi; \
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED_DATA) -allowProvisioningUpdates build 2>&1 | grep -E "error:|warning:|BUILD"; \
	xcrun devicectl device install app --device "$$id" $(PRODUCTS)/Debug-iphoneos/Runner.app; \
	xcrun devicectl device process launch --device "$$id" --terminate-existing $(if $(CONSOLE),--console) $(BUNDLE_ID)

# Regenerates this checkout's project and opens it in Xcode, for the debugger and manual runs.
xcode: project
	open -a Xcode $(PROJECT)

# Uses an already installed iOS Simulator runtime; select a device with SIM.
# Without collecting diagnostics, a failed test doesn't hold the run for minutes in simctl diagnose.
test: project
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=iOS Simulator,name=$(SIM)' \
		-derivedDataPath $(DERIVED_DATA) -collect-test-diagnostics never test 2>&1 | \
		grep -E "error:|warning:|Test |Executed|TEST|\*\*"

clean:
	rm -rf $(DERIVED_DATA)
