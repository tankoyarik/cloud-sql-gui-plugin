#!/bin/bash
# Build build/CloudSQLPlugin.dmg (universal: Apple Silicon + Intel).
#
#   ./create-dmg.sh          asks: 1) Dev  2) Production
#   ./create-dmg.sh dev      ad-hoc signed, no notarization (fast, for local testing)
#   ./create-dmg.sh prod     Developer ID signed, notarized by Apple and stapled
#
# Production needs, once per Mac:
#   - a "Developer ID Application" certificate in your login keychain
#   - a notarytool profile holding your Apple ID app-specific password (never put it in this file):
#       xcrun notarytool store-credentials cloudsqlproxy-gui-app --apple-id <your Apple ID> --team-id <team id>
# Use another profile name with:  NOTARY_PROFILE=<name> ./create-dmg.sh prod
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-}"
if [ -z "$MODE" ]; then
    echo ""
    echo "Select build type:"
    echo "  1) Dev        - no signing or notarization (fast)"
    echo "  2) Production - Developer ID signing + notarization"
    echo ""
    read -rp "Enter 1 or 2: " choice
    case "$choice" in 1) MODE=dev ;; 2) MODE=prod ;; *) echo "Invalid choice."; exit 1 ;; esac
fi

case "$MODE" in
    dev)
        make dmg
        ;;
    prod)
        make release NOTARY_PROFILE="${NOTARY_PROFILE:-cloudsqlproxy-gui-app}"
        xcrun stapler validate build/CloudSQLPlugin.dmg
        ;;
    *)
        echo "Usage: $0 [dev|prod]"; exit 1 ;;
esac

echo ""
echo "Done: build/CloudSQLPlugin.dmg ($MODE)"
shasum -a 256 build/CloudSQLPlugin.dmg
