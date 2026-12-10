#!/bin/bash
# Amp self-hosted orb provider dispatch program for VMPal full VMs (macOS host, Apple silicon).
#
#   AMP_ORB_PROVIDER_TOKEN=$(cat ~/.config/vmpal-orbs/provider-token) \
#     amp orb provider <repo>/provider/dispatch.sh    (launchd/install.sh runs it via provider/run.sh)
#
# Contract (https://ampcode.com/docs/orbs/self-hosted): one run per job, job in env vars:
#   ORB_OPERATION spawn|pause|delete, ORB_ID, ORB_IMAGE, ORB_SNAPSHOT_ID, ORB_TYPE, ORB_TOKEN, AMP_URL
# Every operation is idempotent and finishes well inside Amp's limits (5 min, 10 min for a
# snapshotting pause).
#
# Mapping onto VMPal:
#   orb                -> a VM named $ORB_ID, an APFS clone of a golden VM (or of a snapshot VM)
#   ORB_IMAGE          -> a golden VM built for that image (golden/build.sh), see golden_for_image
#   ORB_SNAPSHOT_ID    -> a shut-down VM named orb-snap-<id> (APFS clone, ~0 bytes until it diverges)
#   ORB_TYPE           -> CPUs and memory from provider/orb-types (small, medium, large; none: medium).
#                         A start that would take this Mac's running VMs past MAX_ORB_CPUS or
#                         MAX_ORB_MEMORY_GB fails with exit 3 and says so.
#   pause (no snap)    -> vmpal suspend: memory AND disk kept, processes survive
#   pause (snap)       -> stop bootstrap + scrub token, shut down, clone to orb-snap-<id>
#   delete             -> vmpal delete --force --permanently
#   bootstrap          -> the image's own amp-headless-bootstrap.service, fed by an env file
set -euo pipefail

VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
HERE=$(cd "$(dirname "$0")" && pwd)
CONF_DIR=${VMPAL_ORBS_CONF:-"$HOME/.config/vmpal-orbs"}
LOCK_DIR="$CONF_DIR/locks"
SNAP_PREFIX=orb-snap-
KEEP_SNAPSHOTS=${KEEP_SNAPSHOTS:-20}
DEFAULT_GOLDEN=${DEFAULT_GOLDEN:-orb-golden-20261210}
ORB_TYPES=${ORB_TYPES:-"$HERE/orb-types"}
DEFAULT_TYPE=medium
# What every running VM on this Mac together may use (12 CPUs, 32 GB): 8 GB stays with macOS.
MAX_ORB_CPUS=${MAX_ORB_CPUS:-12}
MAX_ORB_MEMORY_GB=${MAX_ORB_MEMORY_GB:-24}
mkdir -p "$LOCK_DIR"

log() { printf '[vmpal-orbs %s %s] %s\n' "${ORB_OPERATION:-?}" "${ORB_ID:-?}" "$*" >&2; }
vmpal() { "$VMPAL" --cli "$@"; }

# "<cpus> <memory GB>" for an orb type, from $ORB_TYPES; fails for a type that isn't there.
type_spec() {
  awk -v t="$1" '$1==t {print $2, $3; found=1; exit} END {exit !found}' "$ORB_TYPES"
}

# "<cpus> <memory GB>" that every VM on this Mac except $1 holds: all but stopped and suspended ones,
# whatever made them (a golden build, the user's own VMs).
in_use() {
  vmpal list --json | /usr/bin/python3 -c '
import json, math, sys
c = m = 0
for v in json.load(sys.stdin)["vms"]:
    if v["name"] != sys.argv[1] and v["state"] not in ("stopped", "suspended"):
        c += v["cpuCount"]; m += v["memoryGB"]
print(c, math.ceil(m))' "$1"
}

# Start a VM of <cpus> and <memory GB> if this Mac has room for it. Run under capacity.lock, one
# start at a time, so two spawns can't both count the same room.
start_within_capacity() {  # <vm> <cpus> <memory GB>
  local vm=$1 cpus=$2 mem=$3 used
  used=$(in_use "$vm"); set -- $used
  if [ $(( $1 + cpus )) -gt "$MAX_ORB_CPUS" ] || [ $(( $2 + mem )) -gt "$MAX_ORB_MEMORY_GB" ]; then
    log "no room on this Mac: running VMs use $1 CPUs and $2 GB; this orb needs $cpus and $mem more, past the limit of $MAX_ORB_CPUS CPUs and $MAX_ORB_MEMORY_GB GB. Pause or delete an orb, or pick a smaller type."
    return 3
  fi
  vmpal start "$vm" --background --wait --timeout 3m >/dev/null
}

start_orb() {  # <vm> <cpus> <memory GB>
  export -f vmpal log in_use start_within_capacity
  export VMPAL ORB_OPERATION ORB_ID MAX_ORB_CPUS MAX_ORB_MEMORY_GB
  /usr/bin/lockf -k -t 240 "$LOCK_DIR/.capacity.lock" /bin/bash -c 'set -euo pipefail; start_within_capacity "$@"' _ "$@"
}

# Whether a VM is on vmpal-netproxy: VMPal's network off and vsock port 1024 forwarded to the Mac.
# VMs from a golden built before netproxy (docs/network.md) are on VMPal's NAT instead.
on_netproxy() {
  vmpal info "$1" --json | /usr/bin/python3 -c '
import json, sys; s = json.load(sys.stdin)["settings"]
sys.exit(0 if s["network"] is False and any(f["port"] == 1024 and f["direction"] == "toMac" for f in s["vsockForwards"]) else 1)'
}

# "<cpus> <memory GB>" of an existing VM.
vm_size() {
  vmpal info "$1" --json | /usr/bin/python3 -c 'import json,math,sys; v=json.load(sys.stdin); print(v["cpuCount"], math.ceil(v["memoryGB"]))'
}

# Golden VM for an image: "<image ref> <golden vm>" lines in $CONF_DIR/goldens.
# Amp's default ORB_IMAGE is the x64 image; on an arm64 Mac every image maps to an arm64 golden.
golden_for_image() {
  local img=${1:-} f="$CONF_DIR/goldens" g=""
  if [ -n "$img" ] && [ -f "$f" ]; then g=$(awk -v i="$img" '$1==i {print $2; exit}' "$f"); fi
  echo "${g:-$DEFAULT_GOLDEN}"
}

# VM state, or "absent".
vm_state() {
  vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c \
    'import json,sys; print(json.load(sys.stdin).get("state","unknown"))' 2>/dev/null || echo absent
}

# Write the bootstrap credentials into the orb and (re)start the image's bootstrap unit.
# The token travels as an env var (--env NAME passes this Mac's value), never on a command line.
start_bootstrap() {
  local vm=$1
  ORB_TOKEN=$ORB_TOKEN AMP_URL=${AMP_URL:-} vmpal exec "$vm" --admin --timeout 2m \
    --env ORB_TOKEN --env AMP_URL -- /bin/bash -c '
      set -eu
      f=/home/user/.config/amp/headless-bootstrap.env
      install -d -o user -g user /home/user/.config/amp
      umask 077
      { printf "ORB_TOKEN=%s\n" "$ORB_TOKEN"
        [ -n "$AMP_URL" ] && printf "AMP_URL=%s\n" "$AMP_URL"; } > "$f.tmp"
      chown user:user "$f.tmp"; mv -f "$f.tmp" "$f"
      systemctl restart amp-headless-bootstrap.service
      systemctl is-active amp-headless-bootstrap.service'
}

# Before a disk copy: remove credentials (as Amp's own actor does) and the machine identity
# (machine-id, SSH host keys, Docker engine ID), so clones neither carry the token nor share an IP.
seal_for_clone() {
  vmpal exec "$1" --admin --timeout 2m -- /usr/local/sbin/seal-identity >/dev/null
}

prune_snapshots() {
  vmpal list --json | /usr/bin/python3 -c '
import json, os, sys
prefix, keep = sys.argv[1], int(sys.argv[2])
vms = []
for v in json.load(sys.stdin)["vms"]:
    if not v["name"].startswith(prefix):
        continue
    try:
        created = json.load(open(os.path.join(v["path"], "config.json"))).get("createdAt", "")
    except Exception:
        created = ""
    vms.append((created, v["name"]))
vms.sort()  # ISO-8601 sorts by time; keep the newest N
for _, name in vms[:-keep] if len(vms) > keep else []:
    print(name)' "$SNAP_PREFIX" "$KEEP_SNAPSHOTS" | while read -r old; do
    log "pruning old snapshot VM $old"
    vmpal delete "$old" --force --permanently >/dev/null || true
  done
}

do_spawn() {
  local state type=${ORB_TYPE:-$DEFAULT_TYPE} spec
  if ! spec=$(type_spec "$type"); then
    log "orb type $type doesn't run on this Mac; it runs: $(awk '!/^#/ && NF {printf "%s ", $1}' "$ORB_TYPES")"
    exit 3
  fi
  state=$(vm_state "$ORB_ID")
  case "$state" in
    running) log "already running" ;;
    absent)
      local base="" snap="${SNAP_PREFIX}${ORB_SNAPSHOT_ID:-}"
      base=$(golden_for_image "${ORB_IMAGE:-}")
      if [ -n "${ORB_SNAPSHOT_ID:-}" ] && [ "$(vm_state "$snap")" != absent ]; then
        if on_netproxy "$snap" || ! on_netproxy "$base"; then
          base=$snap; log "creating from project snapshot $snap"
        else
          # Made from a golden before netproxy: it would reach this Mac and the LAN. Amp may still
          # treat the orb as restored and skip .agents/setup; deleting the snapshot in Amp
          # (amp projects snapshots delete) makes the next thread run setup and save a new one.
          log "project snapshot $snap predates netproxy; creating from golden $base instead. Delete the project's snapshot in Amp so .agents/setup runs again."
        fi
      else
        log "creating from golden $base (image ${ORB_IMAGE:-default})"
      fi
      vmpal clone "$base" --name "$ORB_ID" >/dev/null
      set -- $spec
      log "orb type $type: $1 CPUs, $2 GB"
      vmpal set "$ORB_ID" --cpus "$1" --memory "$2" >/dev/null
      start_orb "$ORB_ID" "$1" "$2" ;;
    *)  # stopped, suspended, paused: the size it was made with
      log "resuming from $state"
      on_netproxy "$ORB_ID" || log "warning: this orb predates netproxy and is on VMPal's network (docs/network.md)"
      start_orb "$ORB_ID" $(vm_size "$ORB_ID") ;;
  esac
  # Every spawn (cheap, idempotent): clones and snapshot clones boot with their source's hostname.
  vmpal exec "$ORB_ID" --admin --timeout 1m -- hostnamectl set-hostname "$ORB_ID" >/dev/null || true
  start_bootstrap "$ORB_ID" >/dev/null
  log "bootstrap started"
}

do_pause() {
  local state; state=$(vm_state "$ORB_ID")
  [ "$state" = absent ] && { log "no such orb; nothing to pause"; return 0; }
  if [ -n "${ORB_SNAPSHOT_ID:-}" ]; then
    local snap="${SNAP_PREFIX}${ORB_SNAPSHOT_ID}"
    if [ "$(vm_state "$snap")" = absent ]; then
      # A clone needs a shut-down VM: the orb loses its memory this time (disk is kept).
      # Seal it while running (a suspended or stopped orb's disk still holds its token).
      [ "$state" != running ] && vmpal start "$ORB_ID" --background --wait --timeout 3m >/dev/null
      seal_for_clone "$ORB_ID"
      # seal-identity ends with sync. A guest that hangs late in shutdown (seen once: services stopped,
      # never powered off) would otherwise eat minutes of the 10-minute budget: force it after 60 s.
      if ! vmpal stop "$ORB_ID" --timeout 60s >/dev/null 2>&1; then
        log "graceful shutdown hung; forcing off"
        vmpal stop "$ORB_ID" --force >/dev/null
      fi
      vmpal clone "$ORB_ID" --name "$snap" >/dev/null
      log "saved project snapshot $snap"
      prune_snapshots
      return 0
    fi
    log "snapshot $snap already saved"
  fi
  case "$state" in
    running|paused) vmpal suspend "$ORB_ID" >/dev/null; log "suspended (memory kept)" ;;
    *) log "already $state" ;;
  esac
}

do_delete() {
  if [ "$(vm_state "$ORB_ID")" = absent ]; then log "already gone"; return 0; fi
  vmpal delete "$ORB_ID" --force --permanently >/dev/null
  log "deleted"
}

: "${ORB_OPERATION:?}" "${ORB_ID:?}"
case "$ORB_ID" in *[!A-Za-z0-9._-]*) log "refusing odd ORB_ID"; exit 2 ;; esac

# One job per orb at a time (Amp can retry while a slow job runs): re-run under lockf.
if [ -z "${VMPAL_ORBS_LOCKED:-}" ]; then
  exec /usr/bin/lockf -k -t 600 "$LOCK_DIR/$ORB_ID.lock" /usr/bin/env VMPAL_ORBS_LOCKED=1 "$0" "$@"
fi

started=$(date +%s)
case "$ORB_OPERATION" in
  spawn)  : "${ORB_TOKEN:?spawn needs ORB_TOKEN}"; do_spawn ;;
  pause)  do_pause ;;
  delete) do_delete ;;
  *) log "unknown operation"; exit 2 ;;
esac
log "done in $(( $(date +%s) - started ))s"
