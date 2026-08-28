#!/usr/bin/env bash
# Packages dist/smixer.app into a drag-to-Applications disk image, ready to attach to
# a GitHub Release.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
APP="dist/smixer.app"
DMG="dist/smixer-$VERSION.dmg"

[ -d "$APP" ] || ./build.sh

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
# Gives the mounted window a drag target, which is what people expect from a .dmg.
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create -volname smixer -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "Built $DMG ($(du -h "$DMG" | cut -f1))"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -1
echo "Note: signed with a local certificate. See 'Gatekeeper' in README.md before sharing."
