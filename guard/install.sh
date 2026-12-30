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
launchctl bootstrap system "/Library/LaunchDaemons/$NAME.plist"
echo "sound-guard is running. It writes to /Library/Logs/sound-guard.log each time it restarts the sound service."
