# Amp-hosted orb vs vmpal-mini orb (golden B), 2026-12-09

Threads: hosted `T-01a25e2a-b826-728d-a36f-b31b973593bc` (builtin, a1.small), vmpal-mini
`T-01a25e2a-b77a-7746-b1cd-142cff8dc4db`. Both ran `orb-inventory.sh` parts sys, env, svc, pkgs, mem and
after through the agent's own shell tool. Raw outputs: the scratchpad's `compare/{hosted,self}.<part>.txt`.

## Memory and swap
| | Amp-hosted a1.small | vmpal-mini (B) |
|---|---|---|
| Machine | Firecracker (E2B), x86_64, 2 vCPU, 4 GB | Apple Virtualization, arm64, 4 vCPU, 8 GB |
| Swap | none, no zram | none (B turns the installer's swap partition off) |
| amp-workload.slice | MemoryMax 3 GiB, **MemoryHigh infinity** | MemoryMax 5952M, **MemoryHigh 5556M** (Amp writes `amp-workload.slice.d/resources.conf` at bootstrap) |
| Command scope | memory.oom.group=1, oom_score_adj 500 | same |
| Hog, 128 MiB steps | reached 2.9 GiB, then the kernel OOM-killed the whole command scope (exit 137) in 0.1 s; the agent kept running | **stalled at 5.5 GiB under MemoryHigh throttling for the full 10 minutes** (421,345 `high` events, 0 OOM kills); the agent kept running, the command never finished |

Without swap, MemoryHigh can only reclaim page cache, so an anonymous-memory hog is throttled forever
and never reaches MemoryMax. Hosted a1.small sets no MemoryHigh, so it OOM-kills cleanly. Amp's own
validator demands MemoryHigh < MemoryMax, which the hosted a1.small orb doesn't meet either.

## Fixed during the comparison
- `orb-golden-b` and its orbs shared this Mac's `~/Downloads` **read-write** at `/media/VMPal/Downloads`,
  with clipboard, drag and drop, GPU (virgl), speakers and the 192.168.128.x local network on: VMPal's
  defaults for a new VM. `orb-golden` had them off. Now off on the B golden VM and its orbs, and
  `build-golden-b.sh` turns them off on every build and checks.

## Other differences (not known before)
- **The hosted orb is a different, newer template than the public `amp-orb-arm64` image** B copies:
  Debian 13, system Python 3.13.5 with python-is-python3 and mercurial (no 3.11 build), git 2.55 in
  `/opt/git`, ImageMagick 7.1.2 as `/usr/local/bin/magick`, `glab` and `amp-gitlab-auth-header`,
  E2B helpers (`e2b-seed-certs`, `e2b-chrony-source`, `envd`), and profile.d `prompt.sh`, `shell.sh`,
  `amp-xdg-runtime-dir.sh`. Its amp CLI was 3 hours newer.
- **Hosted had no Docker daemon and no Chromium** at the time of the test (the docker CLI only, no socket).
- `/tmp`: B is tmpfs (RAM-backed, 3.9 GB cap, counts against memory); hosted is on the root disk.
- Disk: hosted 65 GB root. B's guest sees a 922 GB root partition, capped at 64 GB by VMPal's disk
  limit on the Mac, so `df` is misleading and the guest would hit the cap as I/O errors.
- Network: hosted has one NIC, DNS 8.8.8.8, Amp's ports 58321-58323 on 0.0.0.0 with socat forwards.
  B has systemd-resolved with LLMNR listening on all interfaces (5355), DHCP and Amp's ports on 127.0.0.1.
- Services: B also runs cron, systemd-timesyncd, udevd, vmpal-tools, and apt-daily timers; hosted runs
  chrony, rpcbind and envd.
- Packages: 819 hosted vs 1124 B. Most of B's extras are the VMPal OS desktop install (GNOME pieces,
  fprintd, spice-vdagent, grub/shim, kernel); B's home has GNOME's folders (Desktop, Documents and so on).
- Environment: B sets `AMP_DIRECT_DESKTOP_HOST`/`AMP_DIRECT_TERMINAL_HOST`, `MEMORY_PRESSURE_*`, and
  `/usr/share/gnome` in XDG_DATA_DIRS; hosted sets `XDG_RUNTIME_DIR`. B's PATH has `/opt/git/bin`, which
  doesn't exist there.
- ulimits and pids.max scale with memory (B has twice the max user processes); otherwise identical.

## Follow-up: hosted a1.medium (T-01a25e42-0623-7605-8657-a99b30316efb)
Same size as our orbs: x86_64, 4 vCPU, 8 GB, no swap. amp-workload.slice has MemoryMax 6 GiB and
**MemoryHigh infinity**, like a1.small. The hog was OOM-killed cleanly at 6.0 GiB (oom_group_kill 1,
0 `high` events) and the agent kept running. So Amp-hosted orbs set no soft limit at any size tested;
the MemoryHigh tier only appears on our self-hosted orbs, where Amp's bootstrap writes
`/etc/systemd/system/amp-workload.slice.d/resources.conf`.
