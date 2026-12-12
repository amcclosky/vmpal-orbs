#!/bin/bash
# Build the macOS golden VM that runner/mac-runner.sh create clones (docs/mac-runner.md).
#
#   runner/build-golden.sh <name>      e.g. mac-runner-golden-20261212
#
# Steps, each skipped when already done, so run it again after any stop:
#   1. Apple's macOS restore image (IPSW) for virtual Macs, from Apple's catalog, cached on this Mac
#   2. vmpal create from it: macOS installs and signs in to the account VMPal makes (about 6 min)
#   3. VMPal Tools, so vmpal exec works. This needs the screen: the script prints what to click
#      and waits. An agent does it with vmpal ui (or the VMPal MCP's vmpal_act).
#   4. Passwordless sudo for the account, with the password VMPal keeps
#   5. The Amp CLI, then `mac-runner.sh tools` (mise: Command Line Tools, tmux, node, Homebrew, ...)
#      and `mac-runner.sh xcode` (this Mac's Xcode and an iOS Simulator runtime)
#   6. Shut down. The golden must stay shut down: VMPal clones only a shut-down VM.
#
# It holds one of the two macOS VM slots and 4 CPUs / 8 GB while it runs.
set -euo pipefail

VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
HERE=$(cd "$(dirname "$0")" && pwd)
CATALOG=https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml
IPSW_DIR=${IPSW_DIR:-"$HOME/Library/Caches/vmpal-orbs/ipsw"}

vm=${1:?usage: runner/build-golden.sh <name>}
log() { printf '[build-golden %s] %s\n' "$vm" "$*" >&2; }
fail() { log "error: $*"; exit 1; }
vmpal() { "$VMPAL" --cli "$@"; }
state() { vmpal info "$vm" --json 2>/dev/null | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["state"])' 2>/dev/null || echo absent; }
can_exec() { vmpal exec "$vm" --timeout 20s -- /usr/bin/true >/dev/null 2>&1; }
runner() { MAC_RUNNER_GOLDEN=$vm "$HERE/mac-runner.sh" "$@" "$vm"; }

# Wait up to 30 minutes for a step someone does on the VM's screen.
wait_for() {  # <check function> <what to do>
  local i
  "$1" && return 0
  log "needs the screen: $2"
  log "waiting up to 30 minutes, checking every 10 s"
  for i in $(seq 180); do sleep 10; "$1" && return 0; done
  fail "still not done after 30 minutes. Run this script again once it is"
}

# 1. The restore image: the newest one Apple's catalog lists for virtual Macs (VirtualMac2,1).
ipsw=${IPSW:-}
if [ -z "$ipsw" ] && [ "$(state)" = absent ]; then
  mkdir -p "$IPSW_DIR"
  url=$(curl -fsSL "$CATALOG" | /usr/bin/python3 -c '
import plistlib, sys
urls = []
def walk(o, path):
    if isinstance(o, dict):
        for k, v in o.items(): walk(v, path + [k])
    elif isinstance(o, list):
        for v in o: walk(v, path)
    elif isinstance(o, str) and o.endswith(".ipsw") and "VirtualMac2,1" in path:
        urls.append(o)
walk(plistlib.loads(sys.stdin.buffer.read()), [])
print(sorted(set(urls))[-1] if urls else "")') || true
  [ -n "$url" ] || fail "Apple's catalog ($CATALOG) lists no restore image for virtual Macs. Download one and pass it as IPSW=<path>"
  ipsw=$IPSW_DIR/$(basename "$url")
  if [ ! -f "$ipsw" ]; then
    log "downloading $(basename "$url") (about 25 GB) into $IPSW_DIR"
    curl -fL -C - -o "$ipsw.part" "$url" && mv "$ipsw.part" "$ipsw"
  fi
fi

# 2. Install macOS. VMPal makes the account, keeps its password, and macOS signs in to it at boot.
# (create --wait would wait for commands to run, which they can't until step 3.)
if [ "$(state)" = absent ]; then
  log "installing macOS from $(basename "$ipsw") (about 6 minutes)"
  vmpal create --file "$ipsw" --name "$vm" --cpus 4 --memory 8 --disk 128 >/dev/null
fi
vmpal wait "$vm" --until installed --timeout 1h
vmpal set "$vm" --unshare Downloads --clipboard off --drag-and-drop off --local-network off \
  --network on --network-mode shared >/dev/null
[ "$(state)" = running ] || vmpal start "$vm" --background --timeout 5m >/dev/null

# 3. VMPal Tools. They don't install by themselves in a new macOS VM; after a restart, input
# reaches the guest and the installer on VMPal's shared volume runs.
if ! can_exec; then
  if [ ! -f "$IPSW_DIR/.$vm.restarted" ]; then
    log "restarting the VM once, so input reaches it"
    vmpal stop "$vm" --force >/dev/null; vmpal start "$vm" --background --timeout 5m >/dev/null
    mkdir -p "$IPSW_DIR"; touch "$IPSW_DIR/.$vm.restarted"
  fi
  wait_for can_exec "install VMPal Tools in $vm: Spotlight (cmd+space), type Terminal, Return; in Terminal run
    open \"/Volumes/My Shared Files/VMPal Tools/Install VMPal Tools.app\"
  and follow it. macOS asks for Accessibility for VMPal Tools: turn it on in System Settings > Privacy &
  Security > Accessibility and type the account's password (vmpal ui $vm type --file <file with it>;
  the password is in vmpal info $vm --show-password). With vmpal ui $vm status / observe / click."
fi
rm -f "$IPSW_DIR/.$vm.restarted"

# 4. Passwordless sudo. The password travels as an environment variable, never on a command line.
sudo_ok() { vmpal exec "$vm" --timeout 20s -- sudo -n /usr/bin/true >/dev/null 2>&1; }
if ! sudo_ok; then
  log "giving the account passwordless sudo"
  PW=$(vmpal info "$vm" --show-password --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["account"]["password"] or "")')
  [ -n "$PW" ] || fail "VMPal keeps no password for $vm's account (vmpal info $vm)"
  PW=$PW vmpal exec "$vm" --env PW --timeout 2m -- /bin/sh -c \
    'printf "%s\n" "$PW" | sudo -S -p "" /bin/sh -c "echo \"$(id -un) ALL=(ALL) NOPASSWD: ALL\" > /etc/sudoers.d/runner && chmod 440 /etc/sudoers.d/runner"' \
    >/dev/null 2>&1 || true
  unset PW
  wait_for sudo_ok "if macOS shows \"VMPal Tools would like to administer your computer\", click Allow (vmpal ui $vm click --text Allow), then run this script again"
fi

# 5. The Amp CLI, the tools, and Xcode.
if ! vmpal exec "$vm" -- /bin/test -x .local/bin/amp; then
  log "installing the Amp CLI"
  vmpal exec "$vm" --timeout 5m -- /bin/zsh -lc 'curl -fsSL https://ampcode.com/install.sh | bash' >/dev/null
fi
runner tools
runner xcode

# 6. Nothing of a runner's in the golden: no Amp sign-in (mac-runner.sh login makes one per VM).
vmpal exec "$vm" -- /bin/sh -c 'rm -rf ~/.local/share/amp ~/.zsh_history ~/.zsh_sessions' >/dev/null
log "shutting down"
vmpal stop "$vm" --timeout 2m >/dev/null || vmpal stop "$vm" --force >/dev/null
log "done: clone it with MAC_RUNNER_GOLDEN=$vm runner/mac-runner.sh create <runner name>"
