# Proposal: an Amp self-hosted orb provider on VMPal full VMs

**Status:** working prototype, verified end to end with real Amp threads on this Mac (2026-12-09).
These results came from option C (`provision-golden.sh` and the `orb-golden` VM). Option C is retired:
`golden-b/` (VM `orb-golden-b`) replaced it, and the script survives only in Git history.

## End-to-end results (real threads on `vmpal-mini`)

| Check | Result |
|---|---|
| Amp sends `spawn`, orb VM cloned and booted, bootstrap connects | Yes: bootstrap served Amp's setup requests, Amp then started `amp-headless.service`, the thread showed `connected` |
| Agent runs tools in the orb | Yes: `aarch64`, PID 1 `systemd`, user `user`, hostname = `ORB_ID` |
| Docker from agent commands | Yes, after one fix (below): `Hello from Docker!` |
| Amp retries a failed spawn on its own | Yes: the same `ORB_ID` got a second `spawn`, which resumed the stopped VM (5 s) |
| Archive → Amp sends `pause` | Yes: suspended in 2 s |
| A process the agent started survives the pause | Yes: `sleep 6543` still running after resume |

Fixes that only showed up with real threads (all now in the scripts):

- **Docker socket.** Amp runs each agent command through `amp-run-workload` = `sudo systemd-run --scope
  --uid=user`, which keeps sudo's supplementary groups (`root`), not `user`'s, so `docker` group membership
  doesn't apply. Fix: a `docker.socket` drop-in with `SocketMode=0666`. This gives nothing away, since
  `user` already has passwordless root.
- **`set -e` with an unset `ORB_TYPE`.** The type lookup returned a failure status and the script exited
  after the clone, yet the provider logged "Completed job". Optional lookups now always return 0.
- **Hostname** is now set on every spawn, not only on create.

### Project lifecycle (`amcclosky/orb-lifecycle-test`, Amp-hosted repo, `orb-lifecycle-test/` here)

| Thread | What Amp sent | What happened in the VMPal orb |
|---|---|---|
| 1st, no snapshot | `spawn` → `pause` + `ORB_SNAPSHOT_ID` → `spawn` | Clone from golden (5 s), `.agents/setup` ran (with a `docker build`), sealed and saved `orb-snap-…-870dd51d` (2 s), booted again (6 s), `.agents/resume` ran, agent ran |
| 2nd, same commit | `spawn` with that snapshot | Clone from the snapshot (5 s); **setup skipped**; the Docker image built in setup was present; resume ran |
| 3rd, after a push to `main` | `spawn` with the old snapshot → `pause` + new `ORB_SNAPSHOT_ID` → `spawn` | Setup **re-ran** on top of the old snapshot, a fresh snapshot `…-3fd2d188` was saved, then the orb booted, ran resume, and `amp orb services ensure` started the `status` service; its `onamp.dev` portal served the same page as localhost |

One snapshot pause took **227 s**, not 2 s. VMPal's log shows the guest stopping its services
at once but never powering off, until a forced stop. The cause is unknown (the guest journal ends before the final
shutdown stage). Mitigation in `dispatch.sh`: wait 60 s for a graceful shutdown, then force off; the
seal step has already run `sync`.

**Waking a paused orb with its memory kept: verified.** I sent a message to the archived, suspended
thread from the web app. Amp sent `spawn`, and the provider resumed the suspended VM and restarted
bootstrap (10 s). The `sleep 6543` the agent had started before the pause was still running (PID 1484;
running time went from 9 s to 19 s, so it was never restarted).

**Desktop: verified.** Amp installs it at runtime (`amp-desktop.service`, `/opt/amp-desktop`): labwc +
Xwayland + waymote streaming + Chromium, all from the image files in the golden VM. It showed in the thread's
Desktop tab. Opening the tab alone did not start it in this test; `amp orb desktop ensure` in the orb did.

**Terminal: verified.** The thread's Terminal tab attaches to a tmux session in the orb
(`tmux -L amp-terminal`, session `amp-terminal-<thread>`, attached, cwd `/home/user/workspace`, prompt
`user@<ORB_ID>`), through the Amp tunnel.

**Agent driving the Desktop: verified for the browser.** `agent-browser --cdp 9222` (the endpoint that
`amp orb desktop ensure` prints) opened a page, filled a field, read text back and took a screenshot in the
Desktop's Chrome, and the Desktop tab showed it. Control of other desktop apps was not tested.

Every orb feature listed in Amp's docs has now been exercised on VMPal full VMs.

**Provider:** `vmpal-mini` · **Files:** `~/scratch/vmpal-orbs/` (`dispatch.sh`, `provision-golden.sh`, `seal-identity.sh`, this file)

## Summary

Run each Amp orb as its own VMPal Linux VM: an APFS clone of a "golden" VM that is provisioned from the
files of Amp's own orb image. This gets the orb the things containers can't give it: a real kernel,
systemd as PID 1, a real Docker daemon, and **memory kept across pause/resume** (only Amp-hosted orbs,
E2B and exe.dev offer that in Amp's backend table). Clones are near-free and boot in seconds, so the
5-minute spawn limit is never close.

## How Amp's contract maps onto VMPal

Amp runs `amp orb provider ./dispatch.sh`; each job is a run of the script with `ORB_OPERATION`,
`ORB_ID`, `ORB_IMAGE`, `ORB_SNAPSHOT_ID`, `ORB_TYPE`, `ORB_TOKEN`, `AMP_URL` in the environment.

| Amp concept | VMPal implementation |
|---|---|
| Orb `ORB_ID` | A VM named `$ORB_ID`, APFS clone of the golden VM |
| `ORB_IMAGE` | A golden VM provisioned from that image (`~/.config/vmpal-orbs/goldens`); default `orb-golden` |
| `ORB_TYPE` | `vmpal set --cpus/--memory` on the fresh clone (`~/.config/vmpal-orbs/types`) |
| `spawn` (new) | `vmpal clone` → `set` → `start --background --wait` → set hostname → start bootstrap |
| `spawn` (existing) | `vmpal start` (resumes a suspended VM with its memory) → restart bootstrap |
| Bootstrap | The image's own `amp-headless-bootstrap.service`; dispatch writes `ORB_TOKEN`/`AMP_URL` to its `EnvironmentFile` and `systemctl restart`s it: never a duplicate bootstrap |
| `pause` | `vmpal suspend`: disk **and memory** kept |
| `pause` + `ORB_SNAPSHOT_ID` | Resume if suspended, run `seal-identity` (stop bootstrap and executor, blank both env files, reset machine-id / SSH host keys / Docker engine ID), shut down, `vmpal clone` → `orb-snap-<id>` (prunes to the newest 20 by `createdAt`) |
| `spawn` + `ORB_SNAPSHOT_ID` | Clone from `orb-snap-<id>` instead of the golden |
| `delete` | `vmpal delete --force --permanently` (not the Trash) |
| Concurrency | Per-orb `lockf` so a retried job waits for the one running |

## The golden VM

`provision-golden.sh` turns a fresh **VMPal OS 13.8 (Debian 13)** VM, created with account name `user`,
into an orb:

- Unpacks a `docker export` of `amp-orb-arm64:latest` and copies its self-contained trees: `/usr/local`
  (amp, node 26, bun, uv, rg, gh, websocat, python 3.11…), `/opt/{git,amp-wayland,imagemagick}`, `/nix`,
  `/home/user`.
- Installs the image's 118 manually-installed apt packages from Debian 13 + Docker's trixie repo
  (all 118 resolved, with `t64` renames).
- Installs the image's systemd units and slices (`amp-headless*.service`, `amp-*.slice`,
  `websocat.service`), `/etc/docker/daemon.json` (systemd cgroup driver, `amp-workload.slice`),
  passwordless sudo, and the image's `PATH`/`LD_LIBRARY_PATH`.
- Boots to `multi-user.target` (no local desktop); is locked down before cloning: no shared folders,
  clipboard, drag and drop, local-network card, speakers or microphone.
- **Is sealed before cloning** (`seal-identity.sh`). Without this, clones share `/etc/machine-id`, which
  systemd-networkd uses for its DHCP client ID: two orbs running at once got **the same IP**
  (`192.168.64.4`), along with the same SSH host keys and Docker engine ID. After sealing, parallel orbs got
  distinct IPs, machine-ids, keys and hostnames. Sealing also stops the image's env watcher before
  blanking `headless.env`; otherwise it re-enables `amp-headless.service`, which then sits in a device-login
  prompt in every clone.

**Acceptance:** Amp's own `/usr/local/bin/amp-arm64-smoke-test` passes as `user` (ELF checks, node, bun,
uv, nix, labwc/waymote, ImageMagick, ffmpeg, headless Chromium via agent-browser). `docker run hello-world`
works under systemd.

## Measured on this Mac (M-series, macOS 27.0.1, VMPal OS 13.8 guest, 4 CPU / 8 GB orb)

| Operation | Measured | Amp's limit |
|---|---|---|
| `spawn` new orb from golden (clone + type + boot + bootstrap) | **5–6 s** | 5 min |
| 3 `spawn`s in parallel from the same golden | **6 s** total | 5 min each |
| `spawn` from a project snapshot | **5 s** | 5 min |
| `spawn` already-running orb (repeat) | <1 s | 5 min |
| `pause` (suspend, memory kept) | 9 s; repeat 0 s | 5 min |
| `spawn` after pause (resume from saved session) | 1.2 s VM + bootstrap restart = 10 s | 5 min |
| `pause` with `ORB_SNAPSHOT_ID` (resume if needed, seal, shut down, clone) | 2–3 s; repeat 0 s | 10 min |
| `delete` | 1 s; repeat 0 s | 5 min |

| Capability | Full VM (this proposal) | Agent OS VM (alternative tested) |
|---|---|---|
| Runs the exact orb image | No: Debian 13 + image's files; smoke test passes | **Yes**, unchanged |
| systemd as PID 1 | **Yes** | No (`vmpal-init`) |
| Docker daemon in the orb | **Yes** | **No**: iptables/nf_tables refused even as root |
| Memory across pause/resume | **Yes** (processes survived 2 suspend/resume cycles) | No: suspend = stop |
| Project snapshots | Yes, as APFS-cloned VMs | Yes (clone+start+ready in 0.9 s) |
| Network isolation from Mac/LAN | **No by default** (see Risks) | Yes: internet only |
| Saved-memory file (8 GB orb) | 0.34 GB, with a process holding 3 GB of one repeated byte (compresses well; real workloads will save more, up to the orb's memory size) | n/a |
| Disk per orb | APFS clone: only what it writes | same |

Detached processes outlive `vmpal exec` in both (commands run in `vmpal-tools.service`'s cgroup, but
survive it ending).

## Risks and how to handle them

1. **Network isolation (most important).** In VMPal's shared-NAT mode a full VM reached this Mac's
   listening services (Screen Sharing 3283, rapportd) via `192.168.64.1` and the LAN router
   `192.168.2.1`. Orbs run agent code with passwordless sudo, so an in-VM firewall is not a boundary.
   VMPal has no setting for this on full VMs: `vmpal set --internet off` is refused ("internet and
   start command are for Agent OS VMs"). **Mitigation (designed, not yet tested):** host-side `pf` rules
   for the orb subnet (192.168.64.0/24) that allow only public destinations (block RFC1918, link-local and
   the Mac's own addresses), in place before any real workload. Agent OS VMs already behave this way. Also
   worth asking VMPal for an internet-only mode on full VMs.
2. **Snapshot pause loses that orb's memory.** VMPal clones need a shut-down VM. Only the pause that
   saves a project snapshot (after `.agents/setup`) pays this, and Amp then runs `.agents/resume`.
3. **Image drift.** The golden is Debian 13 carrying a Debian 12 image's files. Rebuild the golden when
   Amp's image changes (it's rebuilt often: today's was 1 h old); gate on the smoke test, keep the
   previous golden until new orbs pass. Amp replaces `amp` itself at orb start anyway.
4. **x64 default image.** Amp's default `ORB_IMAGE` is x64; this Mac is arm64. The dispatcher maps
   every image to an arm64 golden. Set `ORB_IMAGE` on the provider to the arm64 reference to make that
   explicit.
5. **Capacity.** One Mac: each running 8 GB orb can hold up to 8 GB of RAM; suspended orbs hold none,
   only their save file. Cap concurrently running orbs (4 VMs ran together here: 3 orbs and an Agent OS VM; the ceiling was not
   probed) and set Idle Orb Cleanup (3–30 days) so `delete` reclaims disk.
6. **Single host, no HA.** Project snapshots live on this Mac only (like Amp's Docker example).

## Rollout

1. Done: real threads connect, run tools and Docker, and pause keeps memory. Next, test a project
   with `.agents/setup` (snapshot path), portals, Terminal and Desktop, and waking a paused orb from the web app. Once a real project
   snapshot exists, check that an orb spawned from it starts its executor only after its own bootstrap
   writes a fresh `headless.env`, never with the source thread's.
2. Add the `pf` egress rules; re-run the reachability probe (expect Mac/LAN blocked, internet open).
3. Run the provider as a LaunchAgent (it needs the logged-in user's VMPal), with
   `AMP_ORB_PROVIDER_TOKEN` read from `~/.config/vmpal-orbs/provider-token` (mode 600).
4. Configure in Amp: orb types `small 2/4`, `medium 4/8`, `large 8/16` (names must match
   `~/.config/vmpal-orbs/types`), Idle Orb Cleanup, Public Portals off.
5. Automate golden rebuilds: `docker pull` → export → new golden → smoke test → swap the `goldens` entry.

## Open items

- **Provider token / account.** The provider belongs to the account that created it; the CLI must be signed in to
  that account to start threads with `--orb-provider vmpal-mini` (otherwise: "not authorized").
- **Don't test with `amp threads continue -x`.** It runs the turn with the LOCAL executor (on the Mac), not
  in the orb. Wake orb threads from the web app.
- Behaviour of a resumed orb whose bootstrap is restarted with a fresh token while the executor
  (`amp-headless.service`) keeps running: matches the unit's design (independent services) but needs the
  real thread to confirm.
- Desktop (Wayland via `/opt/amp-wayland`) and portals untested until a thread connects.
