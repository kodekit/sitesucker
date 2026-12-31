#!/bin/bash
# Builds dist/SiteSpool.app and dist/SiteSpool.dmg for this Mac's processor.
# Set SIGN_IDENTITY to a "Developer ID Application" certificate to sign for distribution.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product SiteSpool
BIN="$(swift build -c release --show-bin-path)/SiteSpool"
APP=dist/SiteSpool.app

rm -rf "$APP" dist/SiteSpool.dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/SiteSpool"
strip -x "$APP/Contents/MacOS/SiteSpool"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict "$APP"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname SiteSpool -srcfolder "$STAGE" -format UDZO dist/SiteSpool.dmg

echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/SiteSpool")) and dist/SiteSpool.dmg"
