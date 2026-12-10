#!/bin/bash
# Turn a fresh VMPal OS (Debian 13) VM into an Amp orb golden VM, using the files of
# Amp's orb image (exported rootfs tarball) as the source of truth.
# Run inside the VM as root:  vmpal exec <vm> --admin -- /bin/bash /tmp/provision-golden.sh
# Inputs: /tmp/orb-rootfs.tar.zst (docker export of the orb image), /tmp/orb-manual-pkgs.txt
#         (apt-mark showmanual from the orb image).
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
SRC=/var/tmp/orbfs

# 0. Headless: orbs need no local desktop (Amp's Desktop feature uses its own Wayland stack).
systemctl set-default multi-user.target

# 1. The orb contract: user `user` with passwordless sudo.
echo 'user ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/90-amp-orb-user
echo 'Defaults!/usr/bin/systemd-run !use_pty' > /etc/sudoers.d/91-amp-workload
chmod 0440 /etc/sudoers.d/90-amp-orb-user /etc/sudoers.d/91-amp-workload

# 2. Unpack the orb image's files.
rm -rf "$SRC"; mkdir -p "$SRC"
apt-get update
apt-get install -y zstd rsync curl ca-certificates gnupg
tar --zstd -xpf /tmp/orb-rootfs.tar.zst -C "$SRC" --numeric-owner

# 3. Docker's apt repo (the image installs docker-ce from it), for trixie.
install -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian trixie stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update

# 4. The image's packages, mapped to Debian 13 names where they were renamed.
pkgs=()
missing=()
while read -r p; do
  [ -z "$p" ] && continue
  case "$p" in
    libncurses5-dev) p=libncurses-dev ;;
    libncursesw5-dev) continue ;;
  esac
  if apt-cache show "$p" >/dev/null 2>&1; then pkgs+=("$p")
  elif apt-cache show "${p}t64" >/dev/null 2>&1; then pkgs+=("${p}t64")
  else missing+=("$p"); fi
done < /tmp/orb-manual-pkgs.txt
apt-get install -y --no-install-recommends "${pkgs[@]}" docker-buildx-plugin docker-compose-plugin
echo "PACKAGES NOT AVAILABLE ON DEBIAN 13: ${missing[*]:-none}"

# 5. Self-contained trees from the image: Amp's tools, CLIs, Nix store, user home.
rsync -a "$SRC/opt/git" "$SRC/opt/amp-wayland" "$SRC/opt/imagemagick" /opt/
rsync -a "$SRC/usr/local/" /usr/local/
rsync -a "$SRC/nix" /
rsync -a "$SRC/home/user/" /home/user/
chown -R user:user /home/user /nix

# 6. Orb system config: systemd units and slices, Docker daemon config, ssh drop-in.
for u in amp-control.slice amp-workload.slice amp.slice amp-headless-bootstrap.service \
         amp-headless.service amp-headless-env.path amp-headless-env.service websocat.service; do
  cp -a "$SRC/etc/systemd/system/$u" /etc/systemd/system/
done
mkdir -p /etc/systemd/system/ssh.service.d /etc/docker
cp -a "$SRC/etc/systemd/system/ssh.service.d/." /etc/systemd/system/ssh.service.d/
cp -a "$SRC/etc/docker/daemon.json" /etc/docker/daemon.json
[ -f "$SRC/etc/tmux.conf" ] && cp -a "$SRC/etc/tmux.conf" /etc/tmux.conf
cp -a "$SRC"/etc/profile.d/. /etc/profile.d/ 2>/dev/null || true
# Same PATH / LD_LIBRARY_PATH the image sets with ENV, for every login and service.
cat > /etc/profile.d/amp-orb-env.sh <<'EOF'
export PATH=/opt/git/bin:/opt/amp-wayland/bin:/opt/imagemagick/bin:/usr/local/bin:/usr/local/sbin:$PATH
export LD_LIBRARY_PATH=/opt/amp-wayland/lib:/opt/imagemagick/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export NODE_OPTIONS=--use-system-ca
EOF
cat > /etc/environment <<'EOF'
PATH="/opt/git/bin:/opt/amp-wayland/bin:/opt/imagemagick/bin:/usr/local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
LD_LIBRARY_PATH="/opt/amp-wayland/lib:/opt/imagemagick/lib"
NODE_OPTIONS="--use-system-ca"
LANG="C.UTF-8"
EOF
# The bootstrap unit needs its env file to exist (spawn writes the real one).
install -d -o user -g user /home/user/.config/amp /home/user/workspace
for f in headless-bootstrap.env headless.env; do
  [ -f /home/user/.config/amp/$f ] || install -m 0600 -o user -g user /dev/null /home/user/.config/amp/$f
done
usermod -aG docker user
# Amp runs agent commands via amp-run-workload = `sudo systemd-run --scope --uid=user`, which keeps
# sudo's supplementary groups (root) instead of user's, so `docker` group membership doesn't apply.
# `user` has passwordless root anyway, so a world-writable socket grants nothing new.
mkdir -p /etc/systemd/system/docker.socket.d
printf '[Socket]\nSocketMode=0666\n' > /etc/systemd/system/docker.socket.d/amp-orb.conf

systemctl daemon-reload
systemctl enable docker containerd ssh websocat.service amp-headless-env.path
systemctl disable amp-headless-bootstrap.service 2>/dev/null || true   # dispatch starts it

rm -rf "$SRC" /tmp/orb-rootfs.tar.zst
apt-get clean
echo PROVISION-DONE
