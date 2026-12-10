#!/bin/bash
# Install or update vmpal-mini's two launchd agents for this user, from this repo:
#   com.amcclosky.vmpal-orbs.netproxy  the orbs' network (netproxy/bin/vmpal-netproxy)
#   com.amcclosky.vmpal-orbs.provider  the Amp orb provider (provider/run.sh)
#
#   launchd/install.sh [netproxy|provider]...     (default: both)
#
# An agent whose plist is unchanged and that is running is left alone. A changed one is reloaded,
# which restarts it: the provider only when it has no job running, since a restart cuts a job short.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
AGENTS="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"
mkdir -p "$AGENTS" "$HOME/Library/Logs/vmpal-orbs" "$HOME/.local/state/vmpal-orbs"
chmod 700 "$HOME/.local/state/vmpal-orbs"

[ -x "$REPO/netproxy/bin/vmpal-netproxy" ] || "$REPO/netproxy/build.sh"

# dispatch.sh runs once per job (spawn, pause, delete), as bash or under lockf; the provider's own
# command line names it too, so match only those.
provider_busy() { pgrep -f '^(/bin/bash|/usr/bin/lockf) .*dispatch\.sh' >/dev/null; }

install_one() {
  local name=$1 label="com.amcclosky.vmpal-orbs.$1"
  local dest="$AGENTS/$label.plist" tmp
  tmp=$(mktemp)
  sed -e "s#@REPO@#$REPO#g" -e "s#@HOME@#$HOME#g" "$REPO/launchd/$name.plist" >"$tmp"
  plutil -lint -s "$tmp"
  if cmp -s "$tmp" "$dest" && launchctl print "$domain/$label" >/dev/null 2>&1; then
    rm -f "$tmp"; echo "$label: unchanged and loaded"; return 0
  fi
  if [ "$name" = provider ]; then
    for _ in $(seq 1 60); do provider_busy || break; sleep 5; done
    provider_busy && { rm -f "$tmp"; echo "$label: a job is still running after 5 minutes; not reloaded" >&2; return 1; }
  fi
  mv -f "$tmp" "$dest"
  launchctl bootout "$domain/$label" 2>/dev/null || true
  # bootout returns before the old process has gone; bootstrap fails until it has.
  for _ in $(seq 1 20); do launchctl bootstrap "$domain" "$dest" 2>/dev/null && break; sleep 0.5; done
  for _ in $(seq 1 20); do launchctl print "$domain/$label" | grep -q "state = running" && break; sleep 0.5; done
  launchctl print "$domain/$label" | grep -q "state = running" || { echo "$label: not running" >&2; return 1; }
  echo "$label: loaded"
}

[ $# -gt 0 ] || set -- netproxy provider
for name in "$@"; do install_one "$name"; done
