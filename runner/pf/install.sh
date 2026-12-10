#!/bin/sh
# Install the macOS runner VM's firewall (runner/pf/mac-runner-pf.sh) as a launchd daemon, or remove it.
#
#   sudo runner/pf/install.sh            install, or update after a change, and start it
#   sudo runner/pf/install.sh --remove   stop it and empty its pf anchor (pf itself stays on)
#
# The daemon runs a root-owned copy in /usr/local/libexec/vmpal-orbs, never this checkout's file.
set -eu
[ "$(id -u)" = 0 ] || { echo "install.sh: run it with sudo" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=com.amcclosky.vmpal-orbs.mac-runner-pf
BIN=/usr/local/libexec/vmpal-orbs/mac-runner-pf.sh
PLIST=/Library/LaunchDaemons/$LABEL.plist

launchctl bootout "system/$LABEL" 2>/dev/null || true
if [ "${1:-}" = --remove ]; then
  pfctl -q -a com.apple/vmpal-mac-runner -F all 2>/dev/null || true
  rm -f "$PLIST" "$BIN" /var/run/vmpal-mac-runner-pf.status
  echo "removed: VMs on VMPal's shared network reach this Mac and its LAN again"
  exit 0
fi
install -d -o root -g wheel -m 755 /usr/local/libexec/vmpal-orbs
install -o root -g wheel -m 755 "$HERE/mac-runner-pf.sh" "$BIN"
install -o root -g wheel -m 644 "$HERE/$LABEL.plist" "$PLIST"
launchctl bootstrap system "$PLIST"
sleep 3
cat /var/run/vmpal-mac-runner-pf.status
