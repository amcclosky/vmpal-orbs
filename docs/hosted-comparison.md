# Amp-hosted orbs vs vmpal-mini orbs

Threads: hosted `T-01a25e2a-b826-728d-a36f-b31b973593bc` (builtin, a1.small), vmpal-mini
`T-01a25e2a-b77a-7746-b1cd-142cff8dc4db`. Both ran `orb-inventory.sh` parts sys, env, svc, pkgs, mem and
after through the agent's own shell tool. The script is `tools/orb-inventory.sh`. First compared 2026-12-09; rechecked 2026-12-10.

## Memory and swap
| | Amp-hosted a1.small | vmpal-mini |
|---|---|---|
| Machine | Firecracker (E2B), x86_64, 2 vCPU, 4 GB | Apple Virtualization, arm64, 4 vCPU, 8 GB |
| Swap | none, no zram | none (vmpal-mini turns the installer's swap partition off) |
| amp-workload.slice | MemoryMax 3 GiB, **MemoryHigh infinity** | MemoryMax 5952M, **MemoryHigh 5556M** (Amp writes `amp-workload.slice.d/resources.conf` at bootstrap) |
| Command scope | memory.oom.group=1, oom_score_adj 500 | same |
| Hog, 128 MiB steps | reached 2.9 GiB, then the kernel OOM-killed the whole command scope (exit 137) in 0.1 s; the agent kept running | **stalled at 5.5 GiB under MemoryHigh throttling for the full 10 minutes** (421,345 `high` events, 0 OOM kills); the agent kept running, the command never finished |

Without swap, MemoryHigh can only reclaim page cache, so an anonymous-memory hog is throttled forever
and never reaches MemoryMax. Hosted a1.small sets no MemoryHigh, so it OOM-kills cleanly. Amp's own
validator demands MemoryHigh < MemoryMax, which the hosted a1.small orb doesn't meet either.

## Fixed during the comparison
- `orb-golden-b` and its orbs shared this Mac's `~/Downloads` **read-write** at `/media/VMPal/Downloads`,
  with clipboard, drag and drop, GPU (virgl), speakers and the 192.168.128.x local network on: VMPal's
  defaults for a new VM. `orb-golden` had them off. Now off on the golden VM and its orbs, and
  `golden/build.sh` turns them off on every build and checks.

## Other differences (not known before)
Rechecked on 2026-12-10 against the rebuilt golden VM `orb-golden-b-new`, on real threads
(`T-01a25e2a-b77a-7746-b1cd-142cff8dc4db` inventory, `T-01a25e4c-5400-722a-91be-d299dbc477ee` Docker and
memory, `T-01a25e49-e0db-74ea-abd2-f444e66a2cd0` Desktop, `T-01a25cbc-1655-748f-9869-d0576cba5d1c` portal and
`.agents/setup`). Items marked **Fixed** are what changed.

- **The hosted orb is a different, newer template than the public `amp-orb-arm64` image** vmpal-mini copies:
  Debian 13, system Python 3.13.5 with python-is-python3 and mercurial (no 3.11 build), git 2.55 in
  `/opt/git`, ImageMagick 7.1.2 as `/usr/local/bin/magick`, `glab` and `amp-gitlab-auth-header`,
  E2B helpers (`e2b-seed-certs`, `e2b-chrony-source`, `envd`), and profile.d `prompt.sh`, `shell.sh`,
  `amp-xdg-runtime-dir.sh`. Its amp CLI was 3 hours newer.
- **Hosted had no Docker daemon and no Chromium** at the time of the test (the docker CLI only, no socket).
- `/tmp`: on the root disk in both. **Fixed 2026-12-10**: vmpal-mini had Debian 13's tmpfs (RAM-backed, 3.9 GB
  cap, counted against memory); the golden now masks `tmp.mount`.
- Disk: hosted 65 GB root; vmpal-mini 57.6 GB (`df` 56G). **Fixed 2026-12-10**: vmpal-mini's guest saw a 922 GB root
  partition, because VMPal OS installs on a 1 TB sparse image that VMPal only caps at the VM's 64 GB
  disk limit, so `df` was misleading and a full disk would have shown up as I/O errors. The build now
  shrinks root to the limit minus 1 GiB at one restart and deletes the installer's swap partition, so
  every partition fits under the cap.
- Network: hosted has one NIC, DNS 8.8.8.8, Amp's ports 58321-58323 on 0.0.0.0 with socat forwards.
  vmpal-mini has systemd-resolved, DHCP and Amp's ports on 127.0.0.1. **Fixed 2026-12-10**: its
  resolved answered LLMNR on all interfaces (5355); LLMNR and mDNS are off now. Its one way out is
  now tap0 to vmpal-netproxy, whose DNS also goes to 8.8.8.8 and which refuses private and
  Tailscale addresses ([network.md](network.md)). Hosted orbs' egress rules weren't measured.
- Services: vmpal-mini also runs cron, systemd-timesyncd, udevd and vmpal-tools; hosted runs chrony, rpcbind and
  envd. **Fixed 2026-12-10**: vmpal-mini's apt-daily timers are off (they took apt's lock under the agent).
- Packages: 819 hosted vs 819 vmpal-mini (was 1124). **Fixed 2026-12-10**: the golden purges VMPal OS's GNOME
  install (gdm, gnome-shell, fprintd, PipeWire, spice-vdagent, gvfs, udisks2 and so on) and GNOME's
  folders and settings in user's home. vmpal-mini's remaining extras are what a VM boots with (kernel,
  grub/shim, initramfs, udev, systemd-resolved, locales), Debian's important-priority tools (cron,
  logrotate, nano, ifupdown), and rsync, acl and Docker's buildx and compose plugins, which vmpal-mini adds.
  Hosted's extras are its newer template's (chrony, socat, Python 3.13 packages). vmpal-mini now also installs
  hosted's `fonts-noto-cjk`, `fonts-noto-color-emoji` and `fonts-freefont-ttf` (824 packages).
- Environment: vmpal-mini sets `AMP_DIRECT_DESKTOP_HOST`/`AMP_DIRECT_TERMINAL_HOST` (Amp's, for self-hosted
  orbs) and `MEMORY_PRESSURE_*` (Debian 13's systemd); hosted sets `XDG_RUNTIME_DIR` (its newer
  template's profile.d). **Fixed 2026-12-10**: `/usr/share/gnome` is gone from XDG_DATA_DIRS (it came
  from gnome-session), and the `/opt/git/bin` Amp puts on PATH exists: vmpal-mini links `/opt/git/bin/git` and
  `/opt/imagemagick/bin/magick` to Debian's binaries, so Amp's own `/usr/local/bin/git` link works too.
- ulimits and pids.max scale with memory (vmpal-mini has twice the max user processes); otherwise identical.

## Follow-up: hosted a1.medium (T-01a25e42-0623-7605-8657-a99b30316efb)
Same size as our orbs: x86_64, 4 vCPU, 8 GB, no swap. amp-workload.slice has MemoryMax 6 GiB and
**MemoryHigh infinity**, like a1.small. The hog was OOM-killed cleanly at 6.0 GiB (oom_group_kill 1,
0 `high` events) and the agent kept running. So Amp-hosted orbs set no soft limit at any size tested;
the MemoryHigh tier only appears on our self-hosted orbs, where Amp's bootstrap writes
`/etc/systemd/system/amp-workload.slice.d/resources.conf`.
