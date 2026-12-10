#!/bin/bash
# Build or update an Amp orb golden VM with option B (golden-b/README.md), from this Mac.
#
#   build-golden-b.sh <vm> [--create] [--tags base,tools,...] [--keep-ansible] [--no-seal]
#
#   --create        make <vm> first from VMPal OS (Debian 13) with the account `user`
#   --tags          run only those parts of ansible/golden.yml (base python tools docker desktop amp vmpal checks)
#   --keep-ansible  leave ansible-core in the VM (it is removed by default, so orbs don't carry it)
#   --no-seal       leave it running and unsealed (for poking at it); otherwise it is sealed and shut down
#
# Fetches upstream/ first when it's missing (fetch-upstream.py). Doesn't touch dispatch.sh or the
# goldens file: point ~/.config/vmpal-orbs/goldens at the new VM only after it passes.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
SYSTEM=${SYSTEM:-"baseOS:VMPal OS 13.8"}
vmpal() { "$VMPAL" --cli "$@"; }

[ $# -ge 1 ] || { sed -n '2,13p' "$0"; exit 2; }
vm=$1; shift
create=0; tags=""; keep_ansible=0; seal=1
while [ $# -gt 0 ]; do
  case "$1" in
    --create) create=1 ;;
    --tags) tags=$2; shift ;;
    --keep-ansible) keep_ansible=1 ;;
    --no-seal) seal=0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

[ -f "$HERE/upstream/MANIFEST.json" ] || python3 -I "$HERE/fetch-upstream.py"

if [ $create = 1 ]; then
  log "creating $vm from $SYSTEM"
  vmpal create "$SYSTEM" --name "$vm" --user user --cpus 4 --memory 8G --disk 64 --wait --timeout 1h
fi
# Orbs run untrusted code: nothing of this Mac's in them. VMPal's defaults share ~/Downloads (read-write),
# the clipboard and drag and drop, and add a second card on the 192.168.128.x network every VM shares.
# Clones keep these settings. Applied on every build, so an older golden VM is fixed too.
share_names=$(vmpal info "$vm" --json | /usr/bin/python3 -c 'import json,sys; [print(f["name"]) for f in json.load(sys.stdin)["settings"]["sharedFolders"]]')
unshare=(); while IFS= read -r n; do [ -n "$n" ] && unshare+=(--unshare "$n"); done <<<"$share_names"
vmpal set "$vm" ${unshare[@]+"${unshare[@]}"} --clipboard off --drag-and-drop off --gpu off --speakers off \
  --microphone off --local-network off --touch-id off >/dev/null
vmpal info "$vm" --json | /usr/bin/python3 -c '
import json,sys; s=json.load(sys.stdin)["settings"]
bad=[k for k in ("clipboard","dragAndDrop","gpuAcceleration") if s[k]]+(["sharedFolders"] if s["sharedFolders"] else [])+(["localNetwork"] if s["localNetwork"]!="off" else [])
sys.exit("still on: "+", ".join(bad) if bad else 0)'
state=$(vmpal info "$vm" --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))')
[ "$state" = running ] || { log "starting $vm"; vmpal start "$vm" --background --wait --timeout 3m >/dev/null; }

stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
mkdir "$stage/golden-b"
cp -R "$HERE/ansible" "$HERE/upstream" "$stage/golden-b/"
cp "$HERE/../seal-identity.sh" "$stage/golden-b/seal-identity.sh"

log "copying the recipe in"
vmpal exec "$vm" --admin -- rm -rf /var/tmp/golden-b
vmpal cp --admin "$stage/golden-b" "$vm:/var/tmp/"

limit=$(vmpal info "$vm" --json | /usr/bin/python3 -c 'import json,sys; print(int(json.load(sys.stdin)["diskLimitGB"]))')
play() {  # play <extra ansible-playbook arguments>
  vmpal exec "$vm" --admin --timeout 2h -- /bin/bash -c '
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive ANSIBLE_PIPELINING=1 ANSIBLE_NOCOLOR=1
    # A fresh VM runs apt at first start (VMPal Tools installs its own packages); wait for it to finish.
    for i in $(seq 1 180); do pgrep -x "apt-get|apt|dpkg" >/dev/null || break; sleep 5; done
    command -v ansible-playbook >/dev/null || { apt-get -o DPkg::Lock::Timeout=600 update -qq; apt-get -o DPkg::Lock::Timeout=600 install -y -qq ansible-core >/dev/null; }
    cd /var/tmp/golden-b
    ansible-playbook -c local -i localhost, ansible/golden.yml -e disk_limit_gb='"$limit"' '"$*"
}

log "running ansible/golden.yml${tags:+ (tags: $tags)}"
play ${tags:+--tags $tags}

# Tag disk stages a shrink of the root partition for the next boot (the initramfs does it).
if vmpal exec "$vm" --admin -- test -e /run/amp-orb-restart-needed; then
  log "restarting $vm to shrink its root partition to the ${limit} GB disk limit"
  vmpal restart "$vm" --wait --timeout 10m >/dev/null
  play --tags disk -e disk_after_reboot=true
fi

if [ $keep_ansible = 0 ]; then
  log "removing ansible-core and the recipe from the VM"
  # Autoremove as the playbook's trim does: without counting Recommends or Suggests.
  vmpal exec "$vm" --admin -- /bin/bash -c 'export DEBIAN_FRONTEND=noninteractive; apt-get purge -y -qq ansible-core python3-apt >/dev/null && apt-get -o APT::AutoRemove::RecommendsImportant=false -o APT::AutoRemove::SuggestsImportant=false autoremove --purge -y -qq >/dev/null; apt-get clean; rm -rf /var/tmp/golden-b /root/.ansible'
fi

if [ $seal = 1 ]; then
  log "sealing and shutting down"
  vmpal exec "$vm" --admin --timeout 2m -- /usr/local/sbin/seal-identity >/dev/null
  vmpal stop "$vm" --timeout 60s >/dev/null 2>&1 || vmpal stop "$vm" --force >/dev/null
fi
log "done: $vm (upstream $(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["image"][:19])' "$HERE/upstream/MANIFEST.json"))"
