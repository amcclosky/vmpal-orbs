#!/bin/bash
# A macOS VM in VMPal that runs an Amp runner (amp --no-tui), so threads can run on macOS
# (docs/mac-runner.md). Not part of the orb provider: Amp doesn't start, pause or delete it.
#
#   runner/mac-runner.sh create [<name>]   clone the macOS golden, start it, set it up, sign in
#   runner/mac-runner.sh setup  [<name>]   rewrite the runner's LaunchAgent from runner/guest, restart it
#   runner/mac-runner.sh login  [<name>]   sign the runner in to Amp (a link to open), start it
#   runner/mac-runner.sh tools  [<name>]   apply runner/guest/mise.toml (tools, Homebrew, settings)
#   runner/mac-runner.sh xcode  [<name>]   install this Mac's Xcode and an iOS Simulator runtime
#   runner/mac-runner.sh start  [<name>]   start the VM; the runner starts with it
#   runner/mac-runner.sh stop   [<name>]   shut the VM down; the runner goes offline
#   runner/mac-runner.sh status [<name>]   the VM's state and the runner's
#   runner/mac-runner.sh delete [<name>]   delete the VM and its sign-in for good
#
# <name> is the VM's name and the runner's ID (default vmpal-mac-runner). The VM is on VMPal's
# shared network: its threads reach the internet, and also this Mac and its LAN.
set -euo pipefail

VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
HERE=$(cd "$(dirname "$0")" && pwd)
GOLDEN=${MAC_RUNNER_GOLDEN:-mac-runner-golden-20261212}  # runner/build-golden.sh builds it
CPUS=${MAC_RUNNER_CPUS:-4}
MEMORY_GB=${MAC_RUNNER_MEMORY_GB:-8}
# The same limits as provider/dispatch.sh: what every running VM on this Mac together may use.
MAX_ORB_CPUS=${MAX_ORB_CPUS:-12}
MAX_ORB_MEMORY_GB=${MAX_ORB_MEMORY_GB:-24}
LABEL=com.vmpal-orbs.amp-runner

cmd=${1:-}
vm=${2:-vmpal-mac-runner}

log() { printf '[mac-runner %s] %s\n' "$vm" "$*" >&2; }
fail() { log "error: $*"; exit 1; }
vmpal() { "$VMPAL" --cli "$@"; }
vm_state() {
  vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c \
    'import json,sys; print(json.load(sys.stdin).get("state","unknown"))' 2>/dev/null || echo absent
}
# A command in the VM, as its account, in a login shell.
guest() { vmpal exec "$vm" "$@"; }

# Start the VM if this Mac has room, counting every running VM as dispatch.sh does.
start_vm() {
  case $(vm_state "$vm") in
    running) return 0 ;;
    absent) fail "there's no VM named $vm. Make it: $0 create $vm" ;;
  esac
  local used; used=$(vmpal list --json | /usr/bin/python3 -c '
import json, math, sys
c = m = 0
for v in json.load(sys.stdin)["vms"]:
    if "cpuCount" not in v: continue  # a computer in the Remote section of VMPal, not a VM
    if v["name"] != sys.argv[1] and v["state"] not in ("stopped", "suspended"):
        c += v["cpuCount"]; m += v["memoryGB"]
print(c, math.ceil(m))' "$vm")
  set -- $used
  if [ $(( $1 + CPUS )) -gt "$MAX_ORB_CPUS" ] || [ $(( $2 + MEMORY_GB )) -gt "$MAX_ORB_MEMORY_GB" ]; then
    fail "no room on this Mac: running VMs use $1 CPUs and $2 GB, and $vm needs $CPUS and $MEMORY_GB more, past $MAX_ORB_CPUS CPUs and $MAX_ORB_MEMORY_GB GB. Pause an orb, or set MAC_RUNNER_CPUS and MAC_RUNNER_MEMORY_GB lower."
  fi
  log "starting the VM ($CPUS CPUs, $MEMORY_GB GB)"
  vmpal start "$vm" --background --wait --timeout 3m >/dev/null ||
    fail "$vm didn't start. macOS allows two macOS VMs running at once; vmpal list shows which run."
}

# Wait until the runner is up in the VM: amp runner list shows it.
runner_up() {
  local i
  for i in $(seq 30); do
    guest --timeout 30s -- "$HOME_IN_VM/.local/bin/amp" runner list 2>/dev/null | grep -qi "$vm" && return 0
    sleep 2
  done
  return 1
}

signed_in() { ! guest --timeout 30s -- "$HOME_IN_VM/.local/bin/amp" account list 2>&1 | grep -q 'No saved accounts'; }

# Name the VM and write the runner's LaunchAgent from runner/guest (do_login then loads it).
setup_guest() {
  start_vm
  guest -- mkdir -p /tmp/mac-runner
  for f in setup-runner.sh "$LABEL.plist"; do vmpal cp "$HERE/guest/$f" "$vm:/tmp/mac-runner/" >/dev/null; done
  guest --timeout 2m -- /bin/sh /tmp/mac-runner/setup-runner.sh "$vm"
  guest -- rm -rf /tmp/mac-runner
}

do_login() {
  start_vm
  if signed_in; then
    log "already signed in to Amp"
  else
    log "signing in: open the link below in a browser signed in to Amp, check the code, and confirm (15 minutes)"
    guest --timeout 15m -- "$HOME_IN_VM/.local/bin/amp" login </dev/null ||
      fail "the sign-in didn't finish. Run $0 login $vm again."
  fi
  # launchd refuses a bootstrap right after a bootout (error 5) until the old job is gone: retry.
  guest --timeout 1m -- /bin/sh -c "launchctl bootout gui/\$(id -u)/$LABEL 2>/dev/null
    for i in 1 2 3 4 5 6; do launchctl bootstrap gui/\$(id -u) \"\$HOME/Library/LaunchAgents/$LABEL.plist\" 2>/dev/null && exit 0; sleep 2; done; exit 1" ||
    fail "launchd didn't load the runner's LaunchAgent in the VM"
  runner_up || fail "the runner didn't start. Its log in the VM: ~/Library/Logs/amp-runner.log ($0 status $vm shows its end)."
  log "runner $vm is up: pick it in a new thread's location picker on ampcode.com"
}

[ "$vm" = "$(printf '%s' "$vm" | tr -cd 'A-Za-z0-9-')" ] && [ ${#vm} -le 63 ] ||
  fail "the name is the runner's ID, which has to be a hostname: letters, digits and hyphens"
account_of() { vmpal info "$1" --json 2>/dev/null | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["account"]["userName"] or "")' 2>/dev/null || true; }
acct=$(account_of "$vm"); [ -n "$acct" ] || acct=$(account_of "$GOLDEN")
HOME_IN_VM=/Users/${acct:-amcclosky}

case $cmd in
  create)
    [ "$(vm_state "$vm")" = absent ] || fail "$vm is there already. Sign it in with: $0 login $vm"
    [ "$(vm_state "$GOLDEN")" = stopped ] || fail "the golden $GOLDEN has to be there and shut down (vmpal list)"
    log "cloning $GOLDEN"
    vmpal clone "$GOLDEN" --name "$vm" >/dev/null
    vmpal set "$vm" --cpus "$CPUS" --memory "$MEMORY_GB" --network on --network-mode shared \
      --local-network off --clipboard off --drag-and-drop off >/dev/null
    setup_guest
    do_login
    ;;
  setup) setup_guest; do_login ;;
  login) do_login ;;
  tools)
    # mise and runner/guest/mise.toml: command-line tools, Homebrew, no automatic updates, no sleep.
    start_vm
    guest --timeout 3m -- /bin/sh -c 'test -x ~/.local/bin/mise || curl -fsSL https://mise.run | sh' >/dev/null ||
      fail "mise didn't install: the VM needs the internet (VMPal's shared network)"
    guest -- mkdir -p .config/mise
    vmpal cp "$HERE/guest/mise.toml" "$vm:.config/mise/config.toml" >/dev/null
    log "running mise bootstrap (Command Line Tools take about 8 minutes the first time)"
    guest --timeout 1h -- /bin/zsh -lc '~/.local/bin/mise bootstrap --yes' >&2 ||
      fail "mise bootstrap failed (above). Run $0 tools $vm again once it's fixed"
    log "on PATH: $(guest -- /bin/zsh -lc 'for t in tmux node rg gh jq uv brew; do command -v $t >/dev/null && printf "%s " $t; done')"
    ;;
  xcode)
    app=${XCODE_APP:-/Applications/Xcode.app}
    want=$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$app/Contents/version.plist" 2>/dev/null) ||
      fail "no Xcode at $app on this Mac. Install it, or set XCODE_APP"
    free=$(vmpal info "$vm" --json 2>/dev/null | /usr/bin/python3 -c \
      'import json,sys; d=json.load(sys.stdin); print(int(d["diskLimitGB"]-d["diskUsedGB"]))') ||
      fail "there's no VM named $vm"
    [ "$free" -ge 30 ] ||
      fail "$vm has ${free} GB left under VMPal's disk limit; Xcode and an iOS runtime need 30. Raise it: vmpal set $vm --disk 128"
    start_vm
    have=$(guest -- /usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' /Applications/Xcode.app/Contents/version.plist 2>/dev/null || true)
    guest -- mkdir -p /tmp/mac-runner
    vmpal cp "$HERE/guest/install-xcode.sh" "$vm:/tmp/mac-runner/" >/dev/null
    archive=- runtime=-
    if [ "$have" != "$want" ]; then
      tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
      log "packing $app (build $want)"
      ditto -c --keepParent "$app" "$tmp/Xcode.cpio"
      log "copying it into the VM"
      vmpal cp "$tmp/Xcode.cpio" "$vm:/tmp/mac-runner/" >/dev/null
      rm -rf "$tmp"
      archive=/tmp/mac-runner/Xcode.cpio
    fi
    # The iOS runtime comes from this Mac too, as Xcode does: no Apple ID in the VM.
    if ! guest -- /bin/sh -c 'xcrun simctl list runtimes 2>/dev/null' | grep -q '^iOS '; then
      cache=${XCODE_CACHE:-$HOME/Library/Caches/vmpal-orbs/xcode}/$want
      bundle=$(ls -d "$cache"/*.exportedBundle 2>/dev/null | head -1 || true)
      if [ -z "$bundle" ]; then
        log "downloading the iOS Simulator runtime for Xcode $want into $cache (about 8 GB; this Mac gets it too)"
        mkdir -p "$cache"
        out=$(cd "$cache" && DEVELOPER_DIR="$app/Contents/Developer" xcodebuild -downloadPlatform iOS -exportPath . 2>&1) ||
          fail "the iOS runtime didn't download: $(printf '%s' "$out" | tail -3)"
        # Xcode can fetch runtimes for single iPhone models as well; keep the general one.
        bundle=$(printf '%s\n' "$out" | sed -n "s/^Exported 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]*' to //p" | head -1)
        [ -d "$bundle" ] || fail "xcodebuild didn't export the iOS runtime into $cache"
        find "$cache" -maxdepth 1 -name '*.exportedBundle' ! -path "$bundle" -exec rm -rf {} +
      fi
      log "copying $(basename "$bundle") into the VM"
      vmpal cp "$bundle" "$vm:/tmp/mac-runner/" >/dev/null
      runtime=/tmp/mac-runner/$(basename "$bundle")
    fi
    guest --timeout 2h -- /bin/sh /tmp/mac-runner/install-xcode.sh "$archive" "$runtime"
    guest -- rm -rf /tmp/mac-runner
    log "Xcode $want and an iOS Simulator runtime are installed"
    ;;
  start)
    start_vm
    runner_up || fail "the VM runs but the runner isn't up. Signed in? $0 login $vm"
    log "runner $vm is up"
    ;;
  stop)
    [ "$(vm_state "$vm")" = stopped ] || vmpal stop "$vm" --timeout 2m >/dev/null || vmpal stop "$vm" --force >/dev/null
    log "shut down; the runner is offline until $0 start $vm"
    ;;
  status)
    s=$(vm_state "$vm"); echo "VM: $s"
    if [ "$s" = running ]; then
      guest --timeout 30s -- "$HOME_IN_VM/.local/bin/amp" runner list 2>&1 | sed 's/^/runner: /'
      guest --timeout 30s -- /usr/bin/tail -5 "$HOME_IN_VM/Library/Logs/amp-runner.log" 2>&1 | sed 's/^/log: /'
    fi
    ;;
  delete)
    [ "$(vm_state "$vm")" = absent ] && { log "no VM named $vm"; exit 0; }
    # Once, just after a command in it was stopped, VMPal said deleted and the VM stayed: check.
    for i in 1 2; do
      vmpal delete "$vm" --force --permanently >/dev/null 2>&1 || true
      sleep 2
      [ "$(vm_state "$vm")" = absent ] && { log "deleted, with its Amp sign-in"; exit 0; }
    done
    fail "$vm is still there after vmpal delete. Look in VMPal (vmpal info $vm)"
    ;;
  *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
