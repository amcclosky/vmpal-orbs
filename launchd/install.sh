#!/bin/bash
# Install or update vmpal-mini's launchd agents for this user, from this repo:
#   com.amcclosky.vmpal-orbs.netproxy          the orbs' network (netproxy/bin/vmpal-netproxy)
#   com.amcclosky.vmpal-orbs.provider          the vmpal-mini orb provider (provider/run.sh)
#   com.amcclosky.vmpal-orbs.provider.<name>   each other provider with a token (provider/providers.sh)
#
#   launchd/install.sh [netproxy|provider|provider:<name>]...
#     netproxy, provider (every provider with a token), provider:<name> (that one); default: all
#
# An agent whose plist is unchanged and that is running is left alone. A changed one is reloaded,
# which restarts it: a provider only when no job is running, since a restart cuts a job short.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
AGENTS="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"
mkdir -p "$AGENTS" "$HOME/Library/Logs/vmpal-orbs" "$HOME/.local/state/vmpal-orbs"
chmod 700 "$HOME/.local/state/vmpal-orbs"

. "$REPO/provider/providers.sh"

# dispatch.sh runs once per job (spawn, pause, delete), as bash or under lockf; the provider's own
# command line names it too, so match only those.
provider_busy() { pgrep -f '^(/bin/bash|/usr/bin/lockf) .*dispatch\.sh' >/dev/null; }

# install_one netproxy | install_one provider <name>
install_one() {
  local kind=$1 name=${2:-} label tmp dest
  tmp=$(mktemp)
  if [ "$kind" = netproxy ]; then
    [ -x "$REPO/netproxy/bin/vmpal-netproxy" ] || "$REPO/netproxy/build.sh"
    label=com.amcclosky.vmpal-orbs.netproxy
    sed -e "s#@REPO@#$REPO#g" -e "s#@HOME@#$HOME#g" "$REPO/launchd/netproxy.plist" >"$tmp"
  else
    valid_provider_name "$name" || { rm -f "$tmp"; echo "odd provider name: $name" >&2; return 1; }
    [ -f "$(provider_token_file "$name")" ] ||
      { rm -f "$tmp"; echo "provider $name: no token in $(provider_token_file "$name")" >&2; return 1; }
    label=$(provider_label "$name")
    # vmpal-mini's run.sh takes no name, so its plist stays as it was before there were others.
    local arg=$'\t\t'"<string>$name</string>"; [ "$name" != vmpal-mini ] || arg=
    sed -e "s#@REPO@#$REPO#g" -e "s#@HOME@#$HOME#g" -e "s#@LABEL@#$label#g" -e "s#@LOG@#$(provider_log "$name")#g" \
        -e "s#^@NAME_ARG@\$#$arg#" -e '/^$/d' "$REPO/launchd/provider.plist" >"$tmp"
  fi
  dest="$AGENTS/$label.plist"
  plutil -lint -s "$tmp"
  if cmp -s "$tmp" "$dest" && launchctl print "$domain/$label" >/dev/null 2>&1; then
    rm -f "$tmp"; echo "$label: unchanged and loaded"; return 0
  fi
  if [ "$kind" = provider ]; then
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
for arg in "$@"; do
  case $arg in
    netproxy) install_one netproxy ;;
    provider)
      names=$(provider_names)
      [ -n "$names" ] || { echo "no provider token in $PROVIDERS_CONF (provider-token or providers/<name>.token)" >&2; exit 1; }
      for name in $names; do install_one provider "$name"; done ;;
    provider:*) install_one provider "${arg#provider:}" ;;
    *) echo "usage: $0 [netproxy|provider|provider:<name>]..." >&2; exit 2 ;;
  esac
done
