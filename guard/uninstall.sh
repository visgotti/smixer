#!/bin/bash
# Removes sound-guard:  sudo ./guard/uninstall.sh
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin
[ "$(id -u)" = 0 ] || { echo "This needs an administrator: run it with sudo."; exit 1; }

NAME=com.visgotti.sound-guard
launchctl bootout "system/$NAME" 2>/dev/null || true
rm -f "/Library/LaunchDaemons/$NAME.plist" "/Library/PrivilegedHelperTools/$NAME"
echo "sound-guard is removed."
