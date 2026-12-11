#!/bin/sh
# Installs the latest Cloud SQL Plugin release into /Applications.
# Downloading with curl (not a browser) means macOS doesn't quarantine the app,
# so the unnotarized build opens without the "Apple could not verify" prompt.
set -eu
DEST="${DEST:-/Applications}"
URL="https://github.com/tankoyarik/cloud-sql-gui-plugin/releases/latest/download/CloudSQLPlugin.dmg"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading $URL"
curl -fsSL -o "$TMP/CloudSQLPlugin.dmg" "$URL"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$TMP/mnt" "$TMP/CloudSQLPlugin.dmg"
[ "$DEST" = /Applications ] && { osascript -e 'quit app "Cloud SQL Plugin"' >/dev/null 2>&1 || true; }
rm -rf "$DEST/Cloud SQL Plugin.app"
cp -R "$TMP/mnt/Cloud SQL Plugin.app" "$DEST/"
hdiutil detach -quiet "$TMP/mnt"
xattr -dr com.apple.quarantine "$DEST/Cloud SQL Plugin.app" 2>/dev/null || true
echo "Installed to $DEST/Cloud SQL Plugin.app"
[ "$DEST" = /Applications ] && open "$DEST/Cloud SQL Plugin.app" || true
