#!/usr/bin/env bash
# Builds smixer.app into dist/. Menu-bar apps need a real bundle (and an
# Info.plist) for the system-audio permission prompt to work, so SwiftPM's bare
# executable is wrapped by hand here.
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="dist/smixer.app"

swift build -c "$CONFIG"
BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH/smixer" "$APP/Contents/MacOS/smixer"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# A real signing identity keeps the audio permission across rebuilds; ad-hoc works
# but is re-prompted whenever the binary changes.
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
if [ -n "$IDENTITY" ]; then
  echo "Signing with: $IDENTITY"
  codesign --force --sign "$IDENTITY" "$APP"
else
  echo "Signing ad-hoc (no Developer ID found)"
  codesign --force --sign - "$APP"
fi

codesign --verify --verbose=1 "$APP"
echo "Built $APP"
