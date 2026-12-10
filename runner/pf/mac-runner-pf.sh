#!/bin/sh
# The macOS runner VM's firewall (docs/mac-runner.md): VMs on VMPal's shared network reach public
# internet addresses, and not this Mac, its LAN, Tailscale or cloud metadata. Runs as root, kept
# alive by launchd (com.amcclosky.vmpal-orbs.mac-runner-pf, runner/pf/install.sh installs it).
#
# The rules live in pf anchor com.apple/vmpal-mac-runner, which /etc/pf.conf's `anchor
# "com.apple/*"` already evaluates, so /etc/pf.conf is unchanged. They apply to the bridge whose
# address is VMPal's shared gateway (192.168.64.1), which exists only while a VM on that network
# runs and may get another name each time. pf can't match a VM's MAC address, so they cover every
# VM on VMPal's shared network, not only the runner: a guest with sudo can take any address there.
#
# Every 2 s it finds the bridge, renders the rules, and loads them when they changed, or when the
# anchor is empty because something reloaded /etc/pf.conf. It turns pf on if it is off.
set -u
ANCHOR=com.apple/vmpal-mac-runner
GW=${VMPAL_SHARED_GATEWAY:-192.168.64.1}
NET=${GW%.*}.0/24
STATUS=/var/run/vmpal-mac-runner-pf.status

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

shared_bridge() {
  for b in $(ifconfig -l); do
    case $b in bridge*) ifconfig "$b" 2>/dev/null | grep -q "inet $GW " && { echo "$b"; return; } ;; esac
  done
}

# This Mac's own addresses, for one that is public; the private ones are in <nonpublic> anyway.
self_addrs() { ifconfig | awk '/inet / && $2 !~ /^127\./ {print $2}' | sort | paste -sd, -; }

render() {  # <bridge>
  cat <<EOF
table <nonpublic> const { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4 }
table <mac> const { $(self_addrs) }
pass in quick on $1 inet proto udp from any port 68 to any port 67
pass in quick on $1 inet proto { udp, tcp } from $NET to $GW port 53
block return in quick on $1 inet from ! $NET to any
block return in quick on $1 inet to <mac>
block return in quick on $1 inet to <nonpublic>
block return in quick on $1 inet6 all
EOF
}

loaded=
while :; do
  br=$(shared_bridge)
  if [ -n "$br" ]; then
    want=$(render "$br")
    if [ "$want" != "$loaded" ] || [ -z "$(pfctl -a "$ANCHOR" -sr 2>/dev/null)" ]; then
      if printf '%s\n' "$want" | pfctl -q -a "$ANCHOR" -f -; then
        loaded=$want
        log "loaded the rules for $br ($NET)"
        echo "rules loaded for $br ($NET) at $(date '+%Y-%m-%d %H:%M:%S')" >"$STATUS"
      else
        log "error: pfctl refused the rules for $br"
      fi
    fi
    pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' || { pfctl -E >/dev/null 2>&1; log "turned pf on"; }
  elif [ -n "$loaded" ] || [ ! -f "$STATUS" ]; then
    pfctl -q -a "$ANCHOR" -F rules 2>/dev/null
    loaded=
    echo "waiting: no VM on VMPal's shared network ($GW) is running" >"$STATUS"
  fi
  sleep 2
done
