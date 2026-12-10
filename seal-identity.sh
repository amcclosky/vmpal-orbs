#!/bin/bash
# Make a VM safe to clone: every clone must boot with its own machine-id (which also drives
# systemd-networkd's DHCP client ID, so clones would otherwise get the SAME IP), SSH host keys
# and Docker engine ID. Run as root right before the VM is shut down for cloning
# (the golden, and an orb about to become a project snapshot).
set -eu
# Stop the env watcher FIRST: changing headless.env makes it (re-)enable and restart the executor.
systemctl stop amp-headless-env.path amp-headless-env.service 2>/dev/null || true
systemctl stop amp-headless-bootstrap.service amp-headless.service 2>/dev/null || true
: > /home/user/.config/amp/headless-bootstrap.env
# A snapshot's executor env belongs to the source thread: clones must not auto-start it.
# Amp's bootstrap writes a fresh headless.env, and the watcher enables + starts the executor.
: > /home/user/.config/amp/headless.env
rm -f /run/amp-headless-env.applied.sha256
systemctl disable amp-headless.service 2>/dev/null || true
: > /etc/machine-id                       # empty => systemd generates a new one at next boot
rm -f /var/lib/dbus/machine-id
rm -f /var/lib/systemd/network/*.lease 2>/dev/null || true
rm -f /etc/ssh/ssh_host_*
rm -f /var/lib/docker/engine-id
# Regenerate SSH host keys at boot when missing.
cat > /etc/systemd/system/regen-ssh-host-keys.service <<'EOF'
[Unit]
Description=Generate SSH host keys for a fresh clone
Before=ssh.service
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A
[Install]
WantedBy=multi-user.target
EOF
systemctl enable regen-ssh-host-keys.service >/dev/null 2>&1
sync
echo SEALED
