APP := build/Cloud SQL Plugin.app
DMG := build/CloudSQLPlugin.dmg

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

dmg: app
	rm -rf build/dmg "$(DMG)" && mkdir -p build/dmg
	cp -R "$(APP)" build/dmg/ && ln -s /Applications build/dmg/Applications
	hdiutil create -quiet -volname "Cloud SQL Plugin" -srcfolder build/dmg -format UDZO "$(DMG)"
	rm -rf build/dmg
	@echo "Built $(DMG)"

install: app
	pkill -x CloudSQLPlugin || true
	rm -rf "/Applications/Cloud SQL Plugin.app"
	cp -R "$(APP)" /Applications/
	open "/Applications/Cloud SQL Plugin.app"

test:
	mkdir -p .build && swiftc Sources/CloudSQLPlugin/Model.swift Tests/main.swift -o .build/selftest && .build/selftest

.PHONY: app dmg install test
