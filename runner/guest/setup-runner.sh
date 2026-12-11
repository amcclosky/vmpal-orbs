#!/bin/sh
# Run in the macOS runner VM as its account (runner/mac-runner.sh copies it in): sets up the VM for
# VMPal's shared network and writes the runner's LaunchAgent, without loading it.
#
#   setup-runner.sh <runner id>
set -eu
id=$1
here=$(cd "$(dirname "$0")" && pwd)

# The macOS research golden came with macfwd, the guest's end of vmpal-netproxy. The runner uses
# VMPal's own network, so take it out: its feth pair would otherwise compete for the default route.
sudo -n launchctl bootout system/com.vmpal-orbs.macfwd 2>/dev/null || true
sudo -n rm -f /Library/LaunchDaemons/com.vmpal-orbs.macfwd.plist
sudo -n ifconfig feth0 destroy 2>/dev/null || true
sudo -n ifconfig feth1 destroy 2>/dev/null || true

# A name of its own, the runner's ID (the golden's clones all say Anthonys-Virtual-Machine).
sudo -n scutil --set ComputerName "$id"
sudo -n scutil --set LocalHostName "$id"
sudo -n scutil --set HostName "$id"

# Threads start in ~/code, or in a Git checkout up to two levels beneath it.
mkdir -p "$HOME/code" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
sed -e "s|@HOME@|$HOME|g" -e "s|@RUNNER_ID@|$id|g" "$here/com.vmpal-orbs.amp-runner.plist" \
  >"$HOME/Library/LaunchAgents/com.vmpal-orbs.amp-runner.plist"
plutil -lint -s "$HOME/Library/LaunchAgents/com.vmpal-orbs.amp-runner.plist"

# The network: VMPal's shared NAT, with DHCP on en0.
for i in $(seq 30); do
  curl -fsS -o /dev/null -m 5 https://ampcode.com && { echo "network: ampcode.com answers"; exit 0; }
  sleep 1
done
echo "setup-runner.sh: the VM can't reach ampcode.com" >&2
exit 1
