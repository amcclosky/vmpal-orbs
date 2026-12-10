#!/bin/bash
# Verifies provider/dispatch.sh's orb lifecycle and its failure handling, on VMs of its own
# (vmpal-verify-*, orb-snap-vmpal-verify-*), cloned from the golden and deleted at the end. It never
# touches other VMs. Each case runs dispatch.sh as Amp would, with a fake token, and checks the exit
# status, the log, and the orb itself: memory kept (a marker process), network through netproxy.
#
#   provider/verify-lifecycle.sh [case...]     cases: see CASES below; none runs them all (~3 min)
#
# Failures VMPal won't produce on demand (a suspend or clone that fails) come from a wrapper around
# VMPal that fails the commands in FAIL_CMD, only those whose arguments hold FAIL_ARG if it's set. A
# damaged saved session is a real one: bytes overwritten. Netproxy down is a launchctl, first on the
# jobs' PATH, that finds no netproxy; the real one keeps running. Jobs prune only snapshots of their
# own (SNAP_PREFIX).
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REAL_VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
GOLDEN=${DEFAULT_GOLDEN:-$(sed -n 's/^export DEFAULT_GOLDEN=\${DEFAULT_GOLDEN:-\(.*\)}$/\1/p' "$HERE/run.sh")}
VM=vmpal-verify-orb
VM2=vmpal-verify-orb2
SNAP_PREFIX=orb-snap-vmpal-verify-
OTHER_PREFIX=orb-snap.vmpal-verify-  # another provider's pool, as providers.sh names them
SNAP_ID=snap
SNAP=$SNAP_PREFIX$SNAP_ID
VMDIR="$HOME/Library/Application Support/VMPal/Virtual Machines"
LINEAGE="${VMPAL_ORBS_CONF:-$HOME/.config/vmpal-orbs}/lineage"
SNAPSHOTS_LOCK="${VMPAL_ORBS_CONF:-$HOME/.config/vmpal-orbs}/locks/.snapshots.lock"
TMP=$(mktemp -d)
CASES=(fresh_spawn suspend_resume idempotent damaged_session lost_network suspend_fails
       gpu_suspend snapshot_no_room snapshot_pause snapshot_spawn snapshot_lock stale_snapshot missing_golden
       clone_fails late_failure unknown_type no_room disk_full log_rotation seal_fails bootstrap_fails
       stuck_running netproxy_down running_golden prune_snapshots separate_pools snapshot_limit
       delete_fails delete)
passed=0; failed=()

vmpal() { "$REAL_VMPAL" --cli "$@"; }
state() { vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["state"])' 2>/dev/null || echo absent; }
in_vm() { vmpal exec "$VM" --admin --timeout 1m -- /bin/bash -c "$1" 2>/dev/null; }
remove() { [ "$(state "$1")" = absent ] || vmpal delete "$1" --force --permanently >/dev/null; rm -f "$LINEAGE/$1"; }
verify_snaps() {
  vmpal list --json | /usr/bin/python3 -c '
import json, sys
for v in json.load(sys.stdin)["vms"]:
    if v["name"].startswith(tuple(sys.argv[1:])): print(v["name"])' "${@:-$SNAP_PREFIX}" "${@:-$OTHER_PREFIX}"
}
remove_snaps() { local s; for s in $(verify_snaps); do remove "$s"; done; }
cleanup() { remove "$VM"; remove "$VM2"; remove_snaps; rm -rf "$TMP"; }
trap cleanup EXIT

# A VMPal that fails the commands named in FAIL_CMD (when FAIL_ARG is set, only those whose
# arguments hold it), as VMPal does, and runs every other one.
cat >"$TMP/vmpal" <<EOF
#!/bin/bash
case " \${FAIL_CMD:-} " in *" \$2 "*)
  case "\$*" in *"\${FAIL_ARG:-}"*)
    echo "vmpal: injected failure of \$2 (verify-lifecycle.sh)" >&2; exit 1 ;;
  esac ;;
esac
exec "$REAL_VMPAL" "\$@"
EOF
# A launchctl that knows no services (launchctl print's exit status for an unknown one).
mkdir -p "$TMP/bin"
printf '#!/bin/bash\nexit 113\n' >"$TMP/bin/launchctl"
chmod +x "$TMP/vmpal" "$TMP/bin/launchctl"

# dispatch <operation> [VAR=value...]: runs a job for $VM; sets $out (its log) and $rc.
dispatch() {
  local op=$1; shift
  out=$(env ORB_OPERATION="$op" ORB_ID="$VM" ORB_TOKEN=verify-fake-token AMP_URL=http://192.0.2.1 \
        DEFAULT_GOLDEN="$GOLDEN" SNAP_PREFIX="$SNAP_PREFIX" VMPAL="$TMP/vmpal" VMPAL_ORBS_LOGS="$TMP/logs" "$@" "$HERE/dispatch.sh" 2>&1)
  rc=$?
  printf '%s\n' "$out" | sed 's/^/      /'
}

check() {  # <what> <command...>
  local what=$1; shift
  if "$@"; then echo "    ok: $what"; else echo "    FAILED: $what"; case_ok=false; fi
}
logs() { grep -qF -- "$1" <<<"$out"; }
not_logs() { ! logs "$1"; }
exits() { [ "$rc" = "$1" ]; }
is() { [ "$(state "$VM")" = "$1" ]; }
online() { in_vm 'for i in 1 2 3 4 5; do curl -sf -o /dev/null -m 5 https://example.com && exit 0; sleep 1; done; exit 1'; }
# Memory kept: a process (a transient unit, since vmpal exec ends its own) and a file in tmpfs.
mark() { in_vm 'systemctl stop verify-marker 2>/dev/null; systemd-run -q --unit verify-marker sleep 100000 && echo kept >/run/verify-marker'; }
marked() { in_vm 'systemctl -q is-active verify-marker && [ -f /run/verify-marker ]'; }
unmarked() { ! marked; }
fresh() { remove "$VM"; dispatch spawn; }  # a running orb from the golden

fresh_spawn() {
  remove "$VM"; dispatch spawn
  check "spawn from the golden succeeds" exits 0
  check "it runs" is running
  check "it reaches the internet through netproxy" online
  check "its hostname is its orb ID" in_vm "[ \"\$(hostname)\" = $VM ]"
}

suspend_resume() {
  [ "$(state "$VM")" = running ] || fresh
  mark
  dispatch pause
  check "pause suspends it" is suspended
  check "pause says so" logs "suspended (memory kept)"
  check "the saved session is on disk" test -f "$VMDIR/$VM.vmpal/state.vzvmsave"
  dispatch spawn
  check "spawn resumes it" exits 0
  check "it resumed from suspended" logs "resuming from suspended"
  check "its processes survived (memory kept)" marked
  check "its network came back" online
}

idempotent() {
  [ "$(state "$VM")" = running ] || fresh
  dispatch spawn
  check "spawn of a running orb succeeds" exits 0
  check "and says it was running" logs "already running"
  dispatch pause; dispatch pause
  check "a second pause succeeds" exits 0
  check "and says it was suspended" logs "already suspended"
  dispatch spawn
  check "spawn resumes it again" exits 0
}

damaged_session() {
  [ "$(state "$VM")" = running ] || fresh
  mark
  dispatch pause
  dd if=/dev/urandom of="$VMDIR/$VM.vmpal/state.vzvmsave" bs=1m count=4 seek=16 conv=notrunc 2>/dev/null
  dispatch spawn
  check "spawn recovers from a saved session that won't restore" exits 0
  check "it says the session was discarded" logs "the saved session didn't restore, so this orb boots afresh"
  check "it runs" is running
  check "it booted afresh (marker process gone)" unmarked
  check "it reaches the internet" online
}

lost_network() {
  [ "$(state "$VM")" = running ] || fresh
  in_vm 'systemctl stop gvforwarder; ip -4 addr flush dev tap0'
  dispatch spawn
  check "spawn of a running orb with no network succeeds" exits 0
  check "its network is back" online
}

suspend_fails() {
  [ "$(state "$VM")" = running ] || fresh
  dispatch pause FAIL_CMD=suspend
  check "a pause whose suspend fails still succeeds" exits 0
  check "it says why" logs "suspend failed, so the orb shuts down instead"
  check "the orb is shut down, disk kept" is stopped
  dispatch spawn
  check "spawn boots it again" exits 0
  check "it reaches the internet" online
}

gpu_suspend() {
  [ "$(state "$VM")" = running ] || fresh
  vmpal set "$VM" --gpu on >/dev/null && vmpal restart "$VM" --apply-settings --wait --timeout 2m >/dev/null
  dispatch pause
  check "pause of a GPU-accelerated orb succeeds" exits 0
  check "it doesn't claim memory was kept" not_logs "suspended (memory kept)"
  check "it says the orb shut down" logs "shut down (memory lost)"
  vmpal set "$VM" --gpu off >/dev/null
  dispatch spawn
  check "spawn boots it again" exits 0
}

snapshot_pause() {
  remove "$SNAP"
  [ "$(state "$VM")" = suspended ] || { [ "$(state "$VM")" = running ] || fresh; dispatch pause; }
  dispatch pause ORB_SNAPSHOT_ID="$SNAP_ID"
  check "a snapshot pause of a suspended orb succeeds" exits 0
  check "it saved the snapshot" is_snap
  check "the orb is shut down" is stopped
}
is_snap() { [ "$(state "$SNAP")" = stopped ]; }

# A snapshot pause boots a suspended orb to seal it; with no room for it, the pause fails and says why.
snapshot_no_room() {
  remove "$SNAP"
  [ "$(state "$VM")" = suspended ] || { [ "$(state "$VM")" = running ] || fresh; dispatch pause; }
  dispatch pause ORB_SNAPSHOT_ID="$SNAP_ID" MAX_ORB_CPUS=1
  check "a snapshot pause with no room to boot the orb fails with exit 3" exits 3
  check "it says why" logs "error: no project snapshot $SNAP was saved: the orb must run to be sealed for it, and this Mac has no room"
  check "no snapshot was saved" [ "$(state "$SNAP")" = absent ]
  check "the orb stays suspended" is suspended
}

# Another job holding the snapshots lock (a prune, say) makes a spawn from a snapshot wait for it.
snapshot_lock() {
  [ "$(state "$SNAP")" = stopped ] || snapshot_pause
  remove "$VM"
  /usr/bin/python3 -c 'import fcntl, sys, time; f = open(sys.argv[1], "w"); fcntl.flock(f, fcntl.LOCK_EX); time.sleep(8)' "$SNAPSHOTS_LOCK" &
  sleep 1; local t=$(date +%s)
  dispatch spawn ORB_SNAPSHOT_ID="$SNAP_ID"
  check "spawn from the snapshot succeeds" exits 0
  check "it waited for the snapshots lock" [ $(( $(date +%s) - t )) -ge 6 ]
  wait
}

snapshot_spawn() {
  [ "$(state "$SNAP")" = stopped ] || snapshot_pause
  remove "$VM"
  dispatch spawn ORB_SNAPSHOT_ID="$SNAP_ID"
  check "spawn from the project snapshot succeeds" exits 0
  check "it used the snapshot" logs "creating from project snapshot $SNAP"
  check "it reaches the internet" online
  remove "$VM"
  dispatch spawn ORB_SNAPSHOT_ID=missing
  check "spawn with a snapshot this Mac lacks falls back to the golden" exits 0
  check "and says so" logs "isn't on this Mac"
}

# A golden rebuilt or replaced since the snapshot was saved: the snapshot is deleted, not used.
stale_snapshot() {
  [ "$(state "$SNAP")" = stopped ] || snapshot_pause
  printf 'orb-golden-old@1\n' >"$LINEAGE/$SNAP"
  remove "$VM"
  dispatch spawn ORB_SNAPSHOT_ID="$SNAP_ID"
  check "spawn with a snapshot of an older golden succeeds" exits 0
  check "it says the snapshot is invalid" logs "project snapshot $SNAP is invalid"
  check "it started from the golden" logs "creating from golden"
  check "the stale snapshot is gone" [ "$(state "$SNAP")" = absent ]
  check "the orb records the current golden" grep -q "^$GOLDEN@" "$LINEAGE/$VM"
}

missing_golden() {
  remove "$VM"
  dispatch spawn DEFAULT_GOLDEN=vmpal-verify-no-such-golden
  check "spawn with a missing golden fails" exits 1
  check "it says what to do" logs "error: the golden VM vmpal-verify-no-such-golden isn't on this Mac. Build it"
  check "no orb was left behind" is absent
}

clone_fails() {
  remove "$VM"
  dispatch spawn FAIL_CMD=clone
  check "spawn whose clone fails fails" exits 1
  check "it says what to do" logs "error: VMPal couldn't clone $GOLDEN"
  check "no orb was left behind" is absent
}

# A spawn that fails after cloning (here: no command runs in the orb) deletes the new orb.
late_failure() {
  remove "$VM"
  dispatch spawn FAIL_CMD=exec
  check "spawn that fails after the clone fails" exits 1
  check "it says it deletes the new orb" logs "leaves no VM behind"
  check "no orb was left behind" is absent
}

unknown_type() {
  dispatch spawn ORB_TYPE=huge
  check "an unknown type fails with exit 3" exits 3
  check "it lists the types" logs "it runs: small medium large"
}

no_room() {
  remove "$VM"
  dispatch spawn MAX_ORB_CPUS=1
  check "a spawn past this Mac's limit fails with exit 3" exits 3
  check "it says what to do" logs "Pause or delete an orb, or pick a smaller type."
  check "no orb was left behind" is absent
}

# A nearly full disk, as a floor above this Mac's free space: no new orb, and a pause shuts the orb
# down instead of saving its memory, but an existing orb still starts.
disk_full() {
  [ "$(state "$VM")" = running ] || fresh
  dispatch pause MIN_FREE_DISK_GB=100000
  check "a pause with no disk for the saved memory succeeds" exits 0
  check "it says why it shut down" logs "saving this orb's"
  check "the orb is shut down, disk kept" is stopped
  dispatch spawn MIN_FREE_DISK_GB=100000
  check "spawn still boots an existing orb" exits 0
  remove "$VM"
  dispatch spawn MIN_FREE_DISK_GB=100000
  check "a new orb on a nearly full disk fails with exit 3" exits 3
  check "it says what to do" logs "this Mac's disk is nearly full"
  check "no orb was made" is absent
}

# A log past LOG_MAX_MB, held open for appending as launchd holds it: kept as <log>.1, and the
# writer carries on from the start of the emptied log. Every provider's log, not only vmpal-mini's;
# a small one is left alone.
log_rotation() {
  local f="$TMP/logs/provider.log" g="$TMP/logs/provider.other.log" small="$TMP/logs/netproxy.log"
  mkdir -p "$TMP/logs"; rm -f "$TMP"/logs/*
  exec 7>>"$f" 8>>"$g"; head -c 2000000 /dev/zero >&7; head -c 2000000 /dev/zero >&8; echo small >"$small"
  dispatch delete LOG_MAX_MB=1
  echo after >&7; echo after >&8; exec 7>&- 8>&-
  check "the big log is kept as provider.log.1" [ "$(stat -f %z "$f.1")" -ge 2000000 ]
  check "the writer carries on at the start of provider.log" [ "$(cat "$f")" = after ]
  check "another provider's big log is kept as provider.other.log.1" [ "$(stat -f %z "$g.1")" -ge 2000000 ]
  check "its writer carries on at the start of it" [ "$(cat "$g")" = after ]
  check "a small log is left alone" eval '[ "$(cat "$small")" = small ] && [ ! -e "$small.1" ]'
}

# A seal that fails saves no snapshot: an unsealed one would carry the thread's token.
seal_fails() {
  remove "$SNAP"
  [ "$(state "$VM")" = running ] || fresh
  dispatch pause ORB_SNAPSHOT_ID="$SNAP_ID" FAIL_CMD=exec
  check "a snapshot pause whose seal fails fails" exits 1
  check "it says why" logs "error: sealing the orb for project snapshot $SNAP failed"
  check "no snapshot was saved" [ "$(state "$SNAP")" = absent ]
  check "the orb still runs" is running
}

bootstrap_fails() {
  remove "$VM"
  dispatch spawn FAIL_CMD=exec FAIL_ARG=ORB_TOKEN
  check "spawn whose bootstrap doesn't start fails" exits 1
  check "it says what to do" logs "error: Amp's bootstrap didn't start in the orb"
  check "no orb was left behind" is absent
}

# A running orb that can't run commands is restarted; one a restart doesn't fix fails the spawn.
stuck_running() {
  [ "$(state "$VM")" = running ] || fresh
  mark
  dispatch spawn FAIL_CMD=wait
  check "spawn of a running orb that can't run commands succeeds" exits 0
  check "it says it restarts it" logs "it runs but can't run commands; restarting it"
  check "it restarted (marker process gone)" unmarked
  check "it reaches the internet" online
  dispatch spawn FAIL_CMD="wait restart"
  check "spawn of one a restart doesn't fix fails" exits 1
  check "it says what to do" logs "error: $VM runs but can't run commands, even after a restart"
  check "the orb is kept" is running
}

netproxy_down() {
  remove "$VM"
  dispatch spawn FAIL_CMD=exec PATH="$TMP/bin:$PATH"
  check "spawn with netproxy down fails" exits 1
  check "it says how to start netproxy" logs "error: the orb has no network: vmpal-netproxy isn't running. Start it"
  check "no orb was left behind" is absent
  check "the real netproxy still runs" eval 'launchctl print "gui/$(id -u)/com.amcclosky.vmpal-orbs.netproxy" | grep -q "state = running"'
}

# A golden that isn't shut down can't be cloned. A running test orb stands in for the golden.
running_golden() {
  [ "$(state "$VM")" = running ] || fresh
  dispatch spawn ORB_ID="$VM2" DEFAULT_GOLDEN="$VM"
  check "spawn from a running golden fails" exits 1
  check "it says what to do" logs "error: the golden VM $VM isn't shut down (running)"
  check "no orb was made" [ "$(state "$VM2")" = absent ]
}

# Snapshots a then b, an orb spawned from a, then a pause that saves c with room for two: b, the least
# recently used, goes, though a is older.
prune_snapshots() {
  remove "$VM"; remove_snaps
  make_snap "$SNAP_PREFIX" a; sleep 1; make_snap "$SNAP_PREFIX" b
  dispatch spawn ORB_SNAPSHOT_ID=a
  check "spawn from the older snapshot succeeds" exits 0
  check "it used it" logs "creating from project snapshot ${SNAP_PREFIX}a"
  dispatch pause ORB_SNAPSHOT_ID=c KEEP_SNAPSHOTS=2
  check "a snapshot pause past KEEP_SNAPSHOTS succeeds" exits 0
  check "it prunes the least recently used snapshot" logs "pruning least recently used snapshot VM ${SNAP_PREFIX}b"
  check "b is gone, with its lineage" eval '[ "$(state "${SNAP_PREFIX}b")" = absent ] && [ ! -e "$LINEAGE/${SNAP_PREFIX}b" ]'
  check "a, older but used since, is kept" [ "$(state "${SNAP_PREFIX}a")" = stopped ]
  check "c, just saved, is kept" [ "$(state "${SNAP_PREFIX}c")" = stopped ]
  remove_snaps
}

# A snapshot of the current golden, as a job would have saved it: make_snap <pool prefix> <id>.
make_snap() {
  local id="$GOLDEN@$(stat -f %m "$(vmpal info "$GOLDEN" --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])')/disk.asif")"
  vmpal clone "$GOLDEN" --name "$1$2" >/dev/null && printf '%s\n' "$id" >"$LINEAGE/$1$2"
}

# Two providers' pools: a job neither boots nor prunes the other pool's snapshots, even the least
# recently used ones, and the other provider's job boots its own.
separate_pools() {
  remove "$VM"; remove_snaps
  make_snap "$OTHER_PREFIX" a; make_snap "$OTHER_PREFIX" b; make_snap "$SNAP_PREFIX" a
  dispatch spawn ORB_SNAPSHOT_ID=b
  check "spawn finds no b in its own pool" logs "project snapshot ${SNAP_PREFIX}b isn't on this Mac"
  check "and starts from the golden" logs "creating from golden $GOLDEN"
  dispatch pause ORB_SNAPSHOT_ID=c KEEP_SNAPSHOTS=1
  check "a snapshot pause past KEEP_SNAPSHOTS succeeds" exits 0
  check "it prunes its own pool's a" logs "pruning least recently used snapshot VM ${SNAP_PREFIX}a"
  check "it prunes nothing of the other pool" not_logs "pruning least recently used snapshot VM $OTHER_PREFIX"
  check "the other pool's a and b, used less recently, are kept" \
    eval '[ "$(state "${OTHER_PREFIX}a")" = stopped ] && [ "$(state "${OTHER_PREFIX}b")" = stopped ]'
  remove "$VM"
  dispatch spawn ORB_SNAPSHOT_ID=b SNAP_PREFIX="$OTHER_PREFIX"
  check "the other provider spawns from its own b" logs "creating from project snapshot ${OTHER_PREFIX}b"
  remove "$VM"; remove_snaps
}

# A pool keeps 25 by default: with 25 saved, saving one more prunes the least recently used only.
snapshot_limit() {
  remove_snaps
  local i
  for i in $(seq -w 1 25); do make_snap "$SNAP_PREFIX" "old$i"; done
  [ "$(state "$VM")" = running ] || fresh
  dispatch pause ORB_SNAPSHOT_ID=new
  check "a snapshot pause with a full pool succeeds" exits 0
  check "it prunes the least recently used, old01" logs "pruning least recently used snapshot VM ${SNAP_PREFIX}old01"
  check "and only that one" [ "$(grep -c 'pruning least recently used' <<<"$out")" = 1 ]
  check "25 remain, the new one among them" \
    eval '[ "$(verify_snaps "$SNAP_PREFIX" | grep -c .)" = 25 ] && [ "$(state "${SNAP_PREFIX}new")" = stopped ]'
  remove_snaps
}

delete_fails() {
  [ "$(state "$VM")" != absent ] || fresh
  dispatch delete FAIL_CMD=delete
  check "a delete VMPal refuses fails" exits 1
  check "it says what to do" logs "error: VMPal couldn't delete $VM"
  check "the orb is still there" eval '[ "$(state "$VM")" != absent ]'
  check "its lineage is kept" test -f "$LINEAGE/$VM"
}

delete() {
  [ "$(state "$VM")" != absent ] || fresh
  dispatch delete
  check "delete succeeds" exits 0
  check "the VM is gone" is absent
  dispatch delete
  check "a second delete succeeds" exits 0
  check "and says so" logs "already gone"
  dispatch pause
  check "pause of a deleted orb succeeds" exits 0
}

[ "$(state "$GOLDEN")" = stopped ] || { echo "golden $GOLDEN isn't a shut-down VM on this Mac" >&2; exit 2; }
for c in "${@:-${CASES[@]}}"; do
  echo "== $c"; case_ok=true; start=$(date +%s)
  "$c"
  echo "   ($(( $(date +%s) - start ))s)"
  if $case_ok; then passed=$((passed + 1)); else failed+=("$c"); fi
done
echo; echo "passed: $passed; failed: ${#failed[@]} ${failed[*]:-}"
[ ${#failed[@]} -eq 0 ]
