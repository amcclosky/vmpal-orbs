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
#
# Failures (provider/verify-lifecycle.sh tests each on VMs of its own): a saved session that won't
# restore is discarded and the orb boots afresh from its disk; an orb whose network didn't come back
# after a resume gets it back; a suspend that fails shuts the orb down instead. What the provider
# can't fix fails the job with "error: <what went wrong>. <what to do>".
set -euo pipefail

VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
HERE=$(cd "$(dirname "$0")" && pwd)
CONF_DIR=${VMPAL_ORBS_CONF:-"$HOME/.config/vmpal-orbs"}
LOCK_DIR="$CONF_DIR/locks"
# This provider's pool of project snapshots: run.sh sets one prefix per provider (providers.sh), and
# verify-lifecycle.sh its own. Jobs use and prune only snapshots with their prefix.
SNAP_PREFIX=${SNAP_PREFIX:-orb-snap-}
# Snapshots each pool keeps. About 5 GB each, so two full pools take about 260 GB of this Mac's disk.
KEEP_SNAPSHOTS=${KEEP_SNAPSHOTS:-25}
DEFAULT_GOLDEN=${DEFAULT_GOLDEN:-orb-golden-20261210b}
ORB_TYPES=${ORB_TYPES:-"$HERE/orb-types"}
DEFAULT_TYPE=medium
# What every running VM on this Mac together may use (12 CPUs, 32 GB): 8 GB stays with macOS.
MAX_ORB_CPUS=${MAX_ORB_CPUS:-12}
MAX_ORB_MEMORY_GB=${MAX_ORB_MEMORY_GB:-24}
# Free disk this Mac keeps for macOS and the running orbs' growth: no new orb below it, and no suspend
# whose saved memory would take the disk below it.
MIN_FREE_DISK_GB=${MIN_FREE_DISK_GB:-20}
# Every provider's log (provider.log, provider.<name>.log) and netproxy.log (launchd/*.plist) are
# kept under this size, plus one older copy.
LOG_DIR=${VMPAL_ORBS_LOGS:-"$HOME/Library/Logs/vmpal-orbs"}
LOG_MAX_MB=${LOG_MAX_MB:-10}
mkdir -p "$LOCK_DIR"

log() { printf '[vmpal-orbs %s %s] %s\n' "${ORB_OPERATION:-?}" "${ORB_ID:-?}" "$*" >&2; }
fail() { log "error: $*"; exit 1; }
vmpal() { "$VMPAL" --cli "$@" 9>&-; }  # fd 9 is the snapshots lock (lock_snapshots); VMs don't hold it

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
    # VMPal also lists remote computers (kind "computer"), which have no size here.
    if v.get("kind") != "computer" and v["name"] != sys.argv[1] and v["state"] not in ("stopped", "suspended"):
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
  start_vm "$vm"
}

# GB free on the volume that holds the VMs (VMPal keeps them under ~/Library).
free_disk_gb() { df -Pk "$HOME" | awk 'NR==2 {print int($4 / 1048576)}'; }

# Fail a new orb when this Mac's disk is below MIN_FREE_DISK_GB: its clone costs nothing at first,
# but it grows up to 64 GB, and a full disk fails every orb's writes.
need_disk_for_new_orb() {
  local free; free=$(free_disk_gb)
  [ "$free" -ge "$MIN_FREE_DISK_GB" ] && return 0
  log "this Mac's disk is nearly full: $free GB free, under the $MIN_FREE_DISK_GB GB it keeps, so no new orb starts. Delete orbs of threads you're done with (in Amp, or fewer days for Idle Orb Cleanup in Settings → Orbs), or old orb-snap-* VMs in VMPal."
  exit 3
}

# Whether this Mac has room to suspend a VM: its saved memory (state.vzvmsave) is up to its memory
# size. Says why not on stdout.
disk_for_suspend() {  # <vm>
  local free mem; free=$(free_disk_gb); set -- $(vm_size "$1"); mem=$2
  [ $(( free - mem )) -ge "$MIN_FREE_DISK_GB" ] && return 0
  echo "this Mac has $free GB free, and saving this orb's $mem GB of memory would leave less than the $MIN_FREE_DISK_GB GB it keeps."
  return 1
}

# Keep the providers' logs and netproxy.log under LOG_MAX_MB: copy a bigger one to <log>.1 and empty it.
# Nothing rotates ~/Library/Logs, and launchd's writers append, so they carry on from the start of
# the emptied file. Lines written between the copy and the emptying are lost. One job at a time.
rotate_logs() {
  /usr/bin/lockf -t 0 "$LOCK_DIR/.logs.lock" /bin/bash -c '
    for f in "$1"/provider*.log "$1/netproxy.log"; do
      [ -n "$(find "$f" -size +"$2"M 2>/dev/null)" ] && cp "$f" "$f.1" && : >"$f"
    done
    true' _ "$LOG_DIR" "$LOG_MAX_MB" 2>/dev/null || true
}

# One line of a vmpal command's error output.
oneline() { tr '\n' ' ' | sed 's/ *$//'; }

# Start a VM and wait until it can run commands. A suspended VM whose saved session won't restore
# (a damaged save, or macOS updated since the suspend) stays suspended, and every retry would fail
# the same way: discard the session and boot afresh from its disk, as VMPal's Restart button does.
start_vm() {
  local vm=$1 err
  err=$(vmpal start "$vm" --background --wait --timeout 2m 2>&1 >/dev/null) && return 0
  err=$(printf '%s' "$err" | oneline)
  if [ "$(vm_state "$vm")" = suspended ]; then
    log "the saved session didn't restore, so this orb boots afresh: its disk is kept, its memory lost. VMPal: $err"
    vmpal stop "$vm" --force >/dev/null
    err=$(vmpal start "$vm" --background --wait --timeout 2m 2>&1 >/dev/null) && return 0
    err=$(printf '%s' "$err" | oneline)
  fi
  fail "$vm didn't start. VMPal: $err. See why in VMPal (vmpal info $vm); Amp retries the spawn, and deleting the orb in Amp gives the thread a new one."
}

start_orb() {  # <vm> <cpus> <memory GB>
  export -f vmpal log fail oneline vm_state in_use start_within_capacity start_vm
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

# Which golden a VM came from: "$LINEAGE_DIR/<vm>" holds the golden's identity, its name and its
# disk's modification time, so a golden rebuilt in place counts as new too. Orbs cloned from a golden
# get it, snapshots inherit it from their orb, and a snapshot whose golden isn't the current one is
# stale: the guest it holds (network, Amp's pieces) is the old golden's.
LINEAGE_DIR="$CONF_DIR/lineage"
mkdir -p "$LINEAGE_DIR"
golden_identity() {  # <golden vm>
  local path; path=$(vmpal info "$1" --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])')
  echo "$1@$(stat -f %m "$path/disk.asif")"
}
lineage() { cat "$LINEAGE_DIR/$1" 2>/dev/null || echo unknown; }
set_lineage() { printf '%s\n' "$2" >"$LINEAGE_DIR/$1"; }  # <vm> <golden identity>

# VM state, or "absent".
vm_state() {
  vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c \
    'import json,sys; print(json.load(sys.stdin).get("state","unknown"))' 2>/dev/null || echo absent
}

# VM state once it has finished starting, stopping, saving or restoring (the user in VMPal, or a job
# that timed out), waiting up to 2 minutes.
settled_state() {
  local s i
  for i in $(seq 60); do
    s=$(vm_state "$1")
    case $s in starting|stopping|saving|restoring|restarting) sleep 2 ;; *) break ;; esac
  done
  echo "$s"
}

# VMPal's message about what's wrong with a VM, if any.
vm_problem() {
  vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c \
    'import json,sys; print((json.load(sys.stdin).get("problem") or "none").replace("\n", " "))' 2>/dev/null || echo none
}

# Shut a VM down, keeping its disk. seal-identity ends with sync. A guest that hangs late in shutdown
# (seen once: services stopped, never powered off) would otherwise eat minutes: force it after 60 s.
shut_down() {
  if ! vmpal stop "$1" --timeout 60s >/dev/null 2>&1; then
    log "graceful shutdown hung; forcing off"
    vmpal stop "$1" --force >/dev/null
  fi
}

# The orb's network (docs/network.md). A suspend or a netproxy restart ends gvforwarder's vsock
# connection, and its redial makes a new tap0, which the kernel gives a random MAC address that
# netproxy drops. Goldens from orb-golden-20261210b pin it with 10-tap0.link; orbs from older goldens
# and project snapshots get the file here, and until then a restart of gvforwarder brings tap0 back.
# With "restart", restart it whatever tap0 says.
ensure_network() {  # <vm> [restart]
  on_netproxy "$1" || return 0
  vmpal exec "$1" --admin --timeout 1m -- /bin/bash -c '
    link=/etc/systemd/network/10-tap0.link
    if [ ! -f "$link" ]; then
      printf "[Match]\nOriginalName=tap0\n\n[Link]\nMACAddressPolicy=none\nMACAddress=5a:94:ef:e4:0c:ee\n" >"$link"
      udevadm control --reload
    fi
    has_addr() { for i in $(seq 40); do ip -4 -o addr show tap0 2>/dev/null | grep -q " inet " && return 0; sleep 0.25; done; return 1; }
    if [ "$1" != restart ] && has_addr; then exit 0; fi
    systemctl restart gvforwarder.service && has_addr' _ "${2:-}" >/dev/null 2>&1 && return 0
  if ! launchctl print "gui/$(id -u)/com.amcclosky.vmpal-orbs.netproxy" 2>/dev/null | grep -q 'state = running'; then
    fail "the orb has no network: vmpal-netproxy isn't running. Start it: launchctl kickstart gui/$(id -u)/com.amcclosky.vmpal-orbs.netproxy (log: ~/Library/Logs/vmpal-orbs/netproxy.log)."
  fi
  fail "the orb got no network address from vmpal-netproxy, even after restarting gvforwarder. Look in the orb (journalctl -u gvforwarder -u systemd-networkd) and in ~/Library/Logs/vmpal-orbs/netproxy.log; Amp retries the spawn."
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

# Project snapshots are shared by every orb's jobs, which run at once under per-orb locks. Choosing a
# snapshot and cloning from it (spawn), deleting a stale one (spawn), and cloning into one and pruning
# (pause) take turns under snapshots.lock, so no job deletes a snapshot another is cloning or has just
# made. macOS has no flock(1): python3 locks this shell's fd 9, and the lock lasts until the fd closes
# (unlock_snapshots, or the job's exit). Each holder only clones and deletes, a few seconds.
lock_snapshots() {
  exec 9>"$LOCK_DIR/.snapshots.lock"
  /usr/bin/python3 -c 'import fcntl, signal; signal.alarm(120); fcntl.flock(9, fcntl.LOCK_EX)' ||
    fail "another job held the project snapshots lock for 2 minutes. Look for a stuck dispatch.sh (ps ax | grep dispatch.sh); Amp retries the job."
}
unlock_snapshots() { exec 9>&-; }

# Keep this pool's KEEP_SNAPSHOTS most recently used snapshots: a snapshot's lineage file is written when it's
# saved and touched when an orb spawns from it, so a quiet project's snapshot in use outlives a busy
# project's superseded ones. A snapshot without a lineage file is stale anyway, and goes first.
prune_snapshots() {
  vmpal list --json | /usr/bin/python3 -c '
import json, os, sys
prefix, keep, lineage = sys.argv[1], int(sys.argv[2]), sys.argv[3]
vms = []
for v in json.load(sys.stdin)["vms"]:
    if not v["name"].startswith(prefix):
        continue
    try:
        used = os.path.getmtime(os.path.join(lineage, v["name"]))
    except OSError:
        used = 0
    vms.append((used, v["name"]))
vms.sort()
for _, name in vms[:-keep] if len(vms) > keep else []:
    print(name)' "$SNAP_PREFIX" "$KEEP_SNAPSHOTS" "$LINEAGE_DIR" | while read -r old; do
    log "pruning least recently used snapshot VM $old"
    vmpal delete "$old" --force --permanently >/dev/null || true
    rm -f "$LINEAGE_DIR/$old"
  done
}

do_spawn() {
  local state type=${ORB_TYPE:-$DEFAULT_TYPE} spec net=""
  if ! spec=$(type_spec "$type"); then
    log "orb type $type doesn't run on this Mac; it runs: $(awk '!/^#/ && NF {printf "%s ", $1}' "$ORB_TYPES")"
    exit 3
  fi
  state=$(settled_state "$ORB_ID")
  case "$state" in
    running)
      log "already running"
      if ! vmpal wait "$ORB_ID" --until ready --timeout 1m >/dev/null 2>&1; then
        log "it runs but can't run commands; restarting it (disk kept)"
        vmpal restart "$ORB_ID" --reset --wait --timeout 2m >/dev/null 2>&1 ||
          fail "$ORB_ID runs but can't run commands, even after a restart. VMPal: $(vm_problem "$ORB_ID"). Look at it in VMPal; deleting the orb in Amp gives the thread a new one."
      fi ;;
    absent)
      local base="" snap="${SNAP_PREFIX}${ORB_SNAPSHOT_ID:-}"
      base=$(golden_for_image "${ORB_IMAGE:-}")
      # The golden's identity; empty when it's missing, which fails below without touching snapshots.
      local current="" lineage_new
      [ "$(vm_state "$base")" = absent ] || current=$(golden_identity "$base")
      [ -z "${ORB_SNAPSHOT_ID:-}" ] || lock_snapshots
      if [ -n "${ORB_SNAPSHOT_ID:-}" ] && [ -n "$current" ] && [ "$(vm_state "$snap")" != absent ] &&
         [ "$(lineage "$snap")" != "$current" ]; then
        # A snapshot of an older golden (or one made before lineage was kept, such as before netproxy).
        # Spawn output shows in the thread's setup log, so the thread sees this line too.
        log "project snapshot $snap is invalid: it was made from golden $(lineage "$snap"), and this Mac's golden is now $current. Deleting it; this orb starts from the golden, Amp runs .agents/setup again and saves a new snapshot."
        vmpal delete "$snap" --force --permanently >/dev/null 2>&1 || true
        rm -f "$LINEAGE_DIR/$snap"
      fi
      if [ -n "${ORB_SNAPSHOT_ID:-}" ] && [ "$(vm_state "$snap")" != absent ]; then
        lineage_new=$(lineage "$snap")
        touch -c "$LINEAGE_DIR/$snap"  # last used now, for prune_snapshots
        base=$snap; log "creating from project snapshot $snap"
      else
        lineage_new=$current
        [ -n "${ORB_SNAPSHOT_ID:-}" ] && log "project snapshot $snap isn't on this Mac; Amp runs .agents/setup again"
        log "creating from golden $base (image ${ORB_IMAGE:-default})"
      fi
      case $(vm_state "$base") in
        absent) fail "the golden VM $base isn't on this Mac. Build it (golden/build.sh $base --create) or point DEFAULT_GOLDEN in provider/run.sh at one that is, then restart the provider." ;;
        stopped) ;;
        *) fail "the golden VM $base isn't shut down ($(vm_state "$base")), and VMPal clones only a shut-down VM. Shut it down: vmpal stop $base." ;;
      esac
      local err
      err=$(vmpal clone "$base" --name "$ORB_ID" 2>&1 >/dev/null) ||
        fail "VMPal couldn't clone $base: $(printf '%s' "$err" | oneline). Check this Mac's free disk space (df -h ~); Amp retries the spawn."
      # Until its bootstrap starts, a spawn that fails (no room, no network, no bootstrap) deletes the
      # orb it made: a retry makes it again in seconds, and no stopped or running VM is left behind.
      trap 'rc=$?; if [ "$rc" != 0 ]; then log "deleting the new orb, so this failed spawn leaves no VM behind"; vmpal delete "$ORB_ID" --force --permanently >/dev/null 2>&1 || true; rm -f "$LINEAGE_DIR/$ORB_ID"; fi; exit "$rc"' EXIT
      set_lineage "$ORB_ID" "$lineage_new"
      unlock_snapshots
      set -- $spec
      log "orb type $type: $1 CPUs, $2 GB"
      if ! err=$(vmpal set "$ORB_ID" --cpus "$1" --memory "$2" 2>&1 >/dev/null); then
        fail "VMPal couldn't size the orb as $type: $(printf '%s' "$err" | oneline). Check provider/orb-types against this Mac's limits (vmpal info $base)."
      fi
      start_orb "$ORB_ID" "$1" "$2" ;;
    stopped|suspended|paused)  # the size it was made with
      log "resuming from $state"
      on_netproxy "$ORB_ID" || log "warning: this orb predates netproxy and is on VMPal's network (docs/network.md)"
      start_orb "$ORB_ID" $(vm_size "$ORB_ID")
      [ "$state" = stopped ] || net=restart ;;
    *) fail "$ORB_ID is $state, which the provider can't start from. VMPal: $(vm_problem "$ORB_ID"). Look at it in VMPal; deleting the orb in Amp gives the thread a new one." ;;
  esac
  ensure_network "$ORB_ID" $net
  # Every spawn (cheap, idempotent): clones and snapshot clones boot with their source's hostname.
  vmpal exec "$ORB_ID" --admin --timeout 1m -- hostnamectl set-hostname "$ORB_ID" >/dev/null || true
  start_bootstrap "$ORB_ID" >/dev/null 2>&1 ||
    fail "Amp's bootstrap didn't start in the orb. Look in it: journalctl -u amp-headless-bootstrap (vmpal exec $ORB_ID --admin -- journalctl -u amp-headless-bootstrap -n 50); Amp retries the spawn."
  trap - EXIT
  log "bootstrap started"
}

do_pause() {
  local state; state=$(settled_state "$ORB_ID")
  [ "$state" = absent ] && { log "no such orb; nothing to pause"; return 0; }
  if [ -n "${ORB_SNAPSHOT_ID:-}" ]; then
    local snap="${SNAP_PREFIX}${ORB_SNAPSHOT_ID}" err rc
    if [ "$(vm_state "$snap")" = absent ]; then
      # A clone needs a shut-down VM: the orb loses its memory this time (disk is kept).
      # Seal it while running (a suspended or stopped orb's disk still holds its token), so a suspended
      # or stopped orb starts first, counted against this Mac's limits like any start. start_vm boots
      # afresh from the disk when a saved session won't restore.
      if [ "$state" != running ]; then
        start_orb "$ORB_ID" $(vm_size "$ORB_ID") || {
          rc=$?
          [ "$rc" != 3 ] || log "error: no project snapshot $snap was saved: the orb must run to be sealed for it, and this Mac has no room to boot it. The orb stays $state, memory and disk kept. Pause or delete another orb; Amp retries the pause."
          exit "$rc"
        }
      fi
      seal_for_clone "$ORB_ID" ||
        fail "sealing the orb for project snapshot $snap failed, so no snapshot was saved (an unsealed one would carry this thread's token). Look in it: vmpal exec $ORB_ID --admin -- /usr/local/sbin/seal-identity; Amp retries the pause."
      shut_down "$ORB_ID"
      lock_snapshots
      err=$(vmpal clone "$ORB_ID" --name "$snap" 2>&1 >/dev/null) ||
        fail "VMPal couldn't clone the orb as project snapshot $snap: $(printf '%s' "$err" | oneline). The orb is shut down with its disk kept. Check this Mac's free disk space (df -h ~); Amp retries the pause."
      set_lineage "$snap" "$(lineage "$ORB_ID")"
      log "saved project snapshot $snap (golden $(lineage "$snap"))"
      prune_snapshots
      return 0
    fi
    log "snapshot $snap already saved"
  fi
  case "$state" in
    running|paused)
      local err
      # A suspend can fail or nearly fill the disk (a save is up to the orb's memory size). Its memory
      # can't be kept then, but its disk can, and Amp's next spawn boots it.
      if ! err=$(disk_for_suspend "$ORB_ID") || ! err="VMPal: $(vmpal suspend "$ORB_ID" 2>&1 >/dev/null)"; then
        log "suspend failed, so the orb shuts down instead: its disk is kept, its memory lost. $(printf '%s' "$err" | oneline)"
        [ "$(settled_state "$ORB_ID")" = suspended ] || shut_down "$ORB_ID"
        err=failed
      fi
      state=$(settled_state "$ORB_ID")
      case "$state:$err" in
        suspended:*) log "suspended (memory kept)" ;;
        stopped:failed) log "shut down (memory lost)" ;;
        # VMPal shuts down a Linux VM with GPU acceleration instead of suspending it.
        stopped:*) log "shut down (memory lost): VMPal can't suspend this orb; a GPU-accelerated Linux VM shuts down instead. Turn its GPU off: vmpal set $ORB_ID --gpu off" ;;
        *) fail "the orb is $state after the pause, neither suspended nor shut down. VMPal: $(vm_problem "$ORB_ID"). Look at it in VMPal; Amp retries the pause." ;;
      esac ;;
    stopped|suspended) log "already $state" ;;
    *) fail "$ORB_ID is $state, which the provider can't pause. VMPal: $(vm_problem "$ORB_ID"). Look at it in VMPal; Amp retries the pause." ;;
  esac
}

do_delete() {
  local err
  if [ "$(settled_state "$ORB_ID")" = absent ]; then rm -f "$LINEAGE_DIR/$ORB_ID"; log "already gone"; return 0; fi
  err=$(vmpal delete "$ORB_ID" --force --permanently 2>&1 >/dev/null) ||
    [ "$(vm_state "$ORB_ID")" = absent ] ||
    fail "VMPal couldn't delete $ORB_ID: $(printf '%s' "$err" | oneline). Delete it in VMPal, or: vmpal delete $ORB_ID --force --permanently."
  rm -f "$LINEAGE_DIR/$ORB_ID"
  log "deleted"
}

: "${ORB_OPERATION:?}" "${ORB_ID:?}"
case "$ORB_ID" in *[!A-Za-z0-9._-]*) log "refusing odd ORB_ID"; exit 2 ;; esac

# One job per orb at a time (Amp can retry while a slow job runs): re-run under lockf.
if [ -z "${VMPAL_ORBS_LOCKED:-}" ]; then
  exec /usr/bin/lockf -k -t 600 "$LOCK_DIR/$ORB_ID.lock" /usr/bin/env VMPAL_ORBS_LOCKED=1 "$0" "$@"
fi

started=$(date +%s)
rotate_logs
case "$ORB_OPERATION" in
  spawn)  : "${ORB_TOKEN:?spawn needs ORB_TOKEN}"
          [ "$(vm_state "$ORB_ID")" != absent ] || need_disk_for_new_orb
          do_spawn ;;
  pause)  do_pause ;;
  delete) do_delete ;;
  *) log "unknown operation"; exit 2 ;;
esac
log "done in $(( $(date +%s) - started ))s"
