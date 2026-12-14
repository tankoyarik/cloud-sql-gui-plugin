APP := build/Cloud SQL Plugin.app
DMG := build/CloudSQLPlugin.dmg
# For `make release`: first "Developer ID Application" certificate in your keychain, and a
# notarytool credentials profile (see the release target). Override either on the command line.
DEVELOPER_ID ?= $(shell security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
NOTARY_PROFILE ?= cloudsqlproxy-gui-app

# Universal binary (Apple Silicon + Intel). Two builds + lipo, because a one-step
# universal `swift build` needs full Xcode, not just the Command Line Tools.
app:
	swift build -c release --triple arm64-apple-macosx14.0
	swift build -c release --triple x86_64-apple-macosx14.0
	rm -rf "$(APP)" && mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	lipo -create -output "$(APP)/Contents/MacOS/CloudSQLPlugin" \
		.build/arm64-apple-macosx/release/CloudSQLPlugin .build/x86_64-apple-macosx/release/CloudSQLPlugin
	cp Info.plist "$(APP)/Contents/"
	cp Assets/AppIcon.icns Assets/MenuBarIcon.png "$(APP)/Contents/Resources/"
	codesign --force --sign - "$(APP)"

dmg: app package

# Packages the already-built $(APP) into $(DMG) without rebuilding (so a Developer ID signature survives).
package:
	rm -rf build/dmg "$(DMG)" && mkdir -p build/dmg
	cp -R "$(APP)" build/dmg/ && ln -s /Applications build/dmg/Applications
	hdiutil create -quiet -volname "Cloud SQL Plugin" -srcfolder build/dmg -format UDZO "$(DMG)"
	rm -rf build/dmg
	@echo "Built $(DMG)"

# Developer ID signing + Apple notarization, so the DMG opens without the Gatekeeper prompt.
# One-time setup (asks for an app-specific password from appleid.apple.com and keeps it in your keychain):
#   xcrun notarytool store-credentials cloudsqlproxy-gui-app --apple-id <your Apple ID> --team-id <team id>
release: app
	@test -n "$(DEVELOPER_ID)" || { echo "No 'Developer ID Application' certificate found in your keychain."; exit 1; }
	@xcrun notarytool history --keychain-profile "$(NOTARY_PROFILE)" >/dev/null 2>&1 || { \
		echo "No notarytool profile '$(NOTARY_PROFILE)'. Create it once with:"; \
		echo "  xcrun notarytool store-credentials $(NOTARY_PROFILE) --apple-id <your Apple ID> --team-id <team id>"; exit 1; }
	codesign --force --options runtime --timestamp --sign "$(DEVELOPER_ID)" "$(APP)"
	codesign --verify --strict --verbose=2 "$(APP)"
	$(MAKE) package
	codesign --force --timestamp --sign "$(DEVELOPER_ID)" "$(DMG)"
	xcrun notarytool submit "$(DMG)" --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(DMG)"
	spctl --assess --type open --context context:primary-signature --verbose "$(DMG)"
	@echo "Notarized $(DMG)"

install: app
	pkill -x CloudSQLPlugin || true
	rm -rf "/Applications/Cloud SQL Plugin.app"
	cp -R "$(APP)" /Applications/
	open "/Applications/Cloud SQL Plugin.app"

test:
	mkdir -p .build && swiftc Sources/CloudSQLPlugin/Model.swift Tests/main.swift -o .build/selftest && .build/selftest

.PHONY: app dmg package release install test
