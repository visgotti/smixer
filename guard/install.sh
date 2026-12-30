#!/bin/bash
# Installs sound-guard as a system service that looks every 30 seconds:  sudo ./guard/install.sh
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin
[ "$(id -u)" = 0 ] || { echo "This needs an administrator: run it with sudo."; exit 1; }
cd "$(dirname "$0")"

NAME=com.visgotti.sound-guard
# launchd runs this as root, so the copy it runs belongs to root and nobody else can change it.
[ -d /Library/PrivilegedHelperTools ] || install -d -o root -g wheel -m 1755 /Library/PrivilegedHelperTools
install -o root -g wheel -m 755 sound-guard "/Library/PrivilegedHelperTools/$NAME"
install -o root -g wheel -m 644 "$NAME.plist" "/Library/LaunchDaemons/$NAME.plist"

launchctl bootout "system/$NAME" 2>/dev/null || true
# An older guard in the middle of a look takes a moment to end, and launchd loads no new one until it has.
for try in {1..30}; do
  launchctl bootstrap system "/Library/LaunchDaemons/$NAME.plist" 2>/dev/null && break
  [ "$try" -lt 30 ] || { echo "macOS did not load sound-guard. Restart the Mac to finish installing it."; exit 1; }
  sleep 1
done
echo "sound-guard is running. It writes to /Library/Logs/sound-guard.log each time it restarts the sound service."
