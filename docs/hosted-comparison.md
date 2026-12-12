# Amp-hosted orbs vs morbs Mac VMPal orbs

Comparison of Amp-hosted orbs (builtin `a1.small` and `a1.medium`) against morbs's Mac VMPal Linux orbs, measured by running `tools/orb-inventory.sh` (`sys`, `env`, `svc`, `pkgs`, `mem`, and `after`) through the agent's own shell tool. First compared 2026-12-09; rechecked 2026-12-10.

## Memory and swap

| | Amp-hosted `a1.small` | morbs Mac VMPal orb (`medium`) |
|---|---|---|
| Machine | Firecracker (E2B), x86_64, 2 vCPU, 4 GB | Apple Virtualization, arm64, 4 vCPU, 8 GB |
| Swap | none, no zram | none (the golden turns the installer's swap partition off) |
| `amp-workload.slice` | `MemoryMax` 3 GiB, **`MemoryHigh` infinity** | `MemoryMax` 5952M, **`MemoryHigh` 5556M** (Amp writes `amp-workload.slice.d/resources.conf` at bootstrap; overridden to `infinity` in the golden) |
| Command scope | `memory.oom.group=1`, `oom_score_adj 500` | same |
| Hog, 128 MiB steps (before `MemoryHigh` override) | reached 2.9 GiB, then the kernel OOM-killed the whole command scope (exit 137) in 0.1 s; the agent kept running | **stalled at 5.5 GiB under `MemoryHigh` throttling for the full 10 minutes** (421,345 `high` events, 0 OOM kills); the agent kept running, the command never finished |

Without swap, `MemoryHigh` can only reclaim page cache, so an anonymous-memory hog is throttled forever and never reaches `MemoryMax`. Hosted `a1.small` sets no `MemoryHigh`, so it OOM-kills cleanly. Amp's own validator demands `MemoryHigh < MemoryMax`, which the hosted `a1.small` orb doesn't meet either. The morbs golden overrides `MemoryHigh=infinity` so runaway commands OOM-kill cleanly.

## Fixed during the comparison

- Early golden builds shared the host Mac's `~/Downloads` **read-write** at `/media/VMPal/Downloads`, with clipboard, drag and drop, GPU (`virgl`), speakers, and the `192.168.128.x` local network on (VMPal's defaults for a new VM). `golden/build.sh` now turns all of them off on every build and asserts they stay off.

## Other differences

Rechecked on 2026-12-10 against a rebuilt golden VM on real threads (inventory, Docker and memory, Desktop, portal, and `.agents/setup`). Items marked **Fixed** describe what changed in the golden recipe.

- **The hosted orb uses a different, newer template than the public `amp-orb-arm64` image** that morbs copies: Debian 13, system Python 3.13.5 with `python-is-python3` and Mercurial (no 3.11 build), git 2.55 in `/opt/git`, ImageMagick 7.1.2 as `/usr/local/bin/magick`, `glab` and `amp-gitlab-auth-header`, E2B helpers (`e2b-seed-certs`, `e2b-chrony-source`, `envd`), and `profile.d` scripts (`prompt.sh`, `shell.sh`, `amp-xdg-runtime-dir.sh`).
- **Hosted had no Docker daemon and no Chromium** at the time of the test (the `docker` CLI only, no socket).
- **`/tmp`**: on the root disk in both. **Fixed 2026-12-10**: Debian 13 defaulted to a RAM-backed `tmpfs` (3.9 GB cap, counted against memory); the golden now masks `tmp.mount`.
- **Disk**: hosted 65 GB root; morbs Mac VM 57.6 GB (`df` 56G). **Fixed 2026-12-10**: VMPal OS installs on a 1 TB sparse image that VMPal only caps at the VM's 64 GB disk limit, so `df` was misleading and a full disk would show up as I/O errors. The build now shrinks root to the limit minus 1 GiB at one restart and deletes the installer's swap partition, so every partition fits under the cap.
- **Network**: hosted has one NIC, DNS `8.8.8.8`, and Amp's ports 58321–58323 on `0.0.0.0` with `socat` forwards. morbs Mac orbs use `systemd-resolved`, DHCP, and Amp's ports on `127.0.0.1`. **Fixed 2026-12-10**: `systemd-resolved` previously answered LLMNR on all interfaces (port 5355); LLMNR and mDNS are now off. The orb's only way out is `tap0` to `morbs-netproxy`, whose DNS also goes to `8.8.8.8` and which refuses private and Tailscale addresses ([network.md](network.md)). Hosted orbs' egress rules weren't measured.
- **Services**: morbs Mac orbs also run `cron`, `systemd-timesyncd`, `udevd`, and `vmpal-tools`; hosted runs `chrony`, `rpcbind`, and `envd`. **Fixed 2026-12-10**: `apt-daily` timers are disabled in the golden (they previously took apt's lock under the agent).
- **Packages**: 819 hosted vs 819 morbs (down from 1124). **Fixed 2026-12-10**: the golden purges VMPal OS's GNOME install (`gdm`, `gnome-shell`, `fprintd`, PipeWire, `spice-vdagent`, `gvfs`, `udisks2`, etc.) and GNOME's folders and settings in `user`'s home. Remaining extras are what a VM boots with (kernel, grub/shim, initramfs, udev, `systemd-resolved`, locales), Debian's important-priority tools (`cron`, `logrotate`, `nano`, `ifupdown`), and `rsync`, `acl`, and Docker's `buildx` and `compose` plugins. Hosted's extras are its newer template's (`chrony`, `socat`, Python 3.13 packages). morbs also installs hosted's `fonts-noto-cjk`, `fonts-noto-color-emoji`, and `fonts-freefont-ttf` (824 packages total).
- **Environment**: morbs sets `AMP_DIRECT_DESKTOP_HOST`/`AMP_DIRECT_TERMINAL_HOST` (Amp's, for self-hosted orbs) and `MEMORY_PRESSURE_*` (Debian 13's systemd); hosted sets `XDG_RUNTIME_DIR` (its newer template's `profile.d`). **Fixed 2026-12-10**: `/usr/share/gnome` is gone from `XDG_DATA_DIRS`, and `/opt/git/bin` exists with `/opt/git/bin/git` and `/opt/imagemagick/bin/magick` linked to Debian's binaries so Amp's own `/usr/local/bin/git` link works too.
- **`ulimit` and `pids.max`** scale with memory (a `medium` 8 GB orb has twice the max user processes of a `small` 4 GB orb); otherwise identical.

## Follow-up: hosted `a1.medium`

Tested on the same size as a `medium` morbs orb: x86_64, 4 vCPU, 8 GB, no swap. `amp-workload.slice` had `MemoryMax` 6 GiB and **`MemoryHigh` infinity**, like `a1.small`. The memory hog was OOM-killed cleanly at 6.0 GiB (`oom_group_kill 1`, 0 `high` events) and the agent kept running. Amp-hosted orbs set no soft limit at any size tested; the `MemoryHigh` tier only appears on self-hosted orbs, where Amp's bootstrap writes `/etc/systemd/system/amp-workload.slice.d/resources.conf`.
