# Modal orb provider (`modal/`)

`modal/` is morbs's cloud backend: a self-hosted [Amp orb provider](https://ampcode.com/docs/orbs/self-hosted) that runs on [Modal](https://modal.com) instead of a local Mac. Each orb is a VM-runtime Modal Sandbox started from Amp's x64 orb image. A pause saves both the orb's disk and its memory, so a waking orb keeps its processes for up to a week and its files until it is deleted. Nothing in `provider/`, `golden/`, `netproxy/`, or `launchd/` is shared with it.

## How it fits together

| Piece | Runs on | What it does |
|---|---|---|
| `modal/app.py` | Modal, app `amp-orbs-<name>` | `provider`: runs `amp orb provider modal/dispatch.py` in one container for up to 24 hours, plus a maintenance pass every 15 minutes. `keepalive`: a cron every 5 minutes that starts `provider` when no call of it is running |
| `modal/dispatch.py` | The provider's container, once per job | Spawns, pauses, and deletes orb sandboxes ([below](#amps-jobs-as-modal-calls)) |
| `modal/orb-types` | Data | Amp's orb sizes mapped to Modal CPU cores and memory |
| `modal/verify.py` | Any machine with Modal credentials | Verifies the lifecycle and failure paths on a throwaway app of its own |

Per provider, in its Modal environment: the app `amp-orbs-<name>`, the Secret `amp-orbs-<name>-token` (key `AMP_ORB_PROVIDER_TOKEN`), the Volume `amp-orbs-<name>-state` (one JSON record per orb and per project snapshot, plus `base.json`), and the Dict `amp-orbs-<name>-provider` (the running provider call).

**Give each provider its own Modal environment.** Two providers that pin the same Amp image in one environment can end up sharing one Modal image, which either provider could later delete.

### Amp's jobs, as Modal calls

| Amp | `modal/dispatch.py` |
|---|---|
| Orb `ORB_ID` | While running, a sandbox named `ORB_ID`, with memory snapshots enabled |
| `spawn`, new | A sandbox from the project snapshot if the pool has it, else from Amp's image as pinned ([below](#amps-image-pinned-by-digest)); then starts Docker and the bootstrap |
| `spawn`, paused | Restores its memory snapshot while it has at least an hour left, else boots its newest disk image; then restarts the bootstrap |
| `pause` | Takes a filesystem snapshot (the disk, kept until delete), then a memory snapshot, which ends the sandbox |
| `pause` with `ORB_SNAPSHOT_ID` | Also boots the new disk in a second sandbox, scrubs the thread's credentials, and saves that as the project snapshot; the pool keeps 25 (`KEEP_SNAPSHOTS`) |
| `delete` | Terminates the sandbox and deletes its disk images and record. Memory snapshots can't be deleted explicitly; they expire |
| `ORB_TYPE` | `modal/orb-types`: the type is the hard limit, and half of it is the request (Modal bills the larger of request and use) |

Modal sandboxes don't run systemd, so `spawn` does what the image's units would: it points Docker at the `cgroupfs` driver, starts `dockerd` with its socket open to `user` (as on morbs's Mac provider), and starts `amp orb bootstrap` detached, as `user`, with `ORB_TOKEN` and `AMP_URL` in its environment only.

### Amp's image, pinned by digest

Modal pulls an image tag once and caches that copy, so `amp-orb:latest` would stay frozen at its first pull. Every 6 hours the maintenance pass reads Amp's image from its registry and pins a new digest in `base.json` (pulling it during maintenance rather than at spawn) when either:

- **Amp changed the orb runtime**: a build step, `ENV`, or the files of a `COPY` layer (the Desktop stack, helper scripts, git). Not the `amp` binary itself, which changes with every release and which an orb updates as it starts. Because Amp's builders stamp new timestamps, identical files can arrive in new layer digests several times a day; the check compares file contents, just as `golden/fetch-upstream.py` does.
- **The pinned image is 7 days old**, which picks up package updates (such as Debian updates) that Amp rebuilds without changing its Dockerfile steps.

A replaced base image is deleted 8 days later, once no memory snapshot can still need it. Disks and project snapshots made from it keep working. A spawn with an `ORB_IMAGE` other than Amp's default uses that image as is.

### When something goes wrong

| What happens | What the provider does |
|---|---|
| An orb's memory chain is within an hour of Modal's 7-day expiry | Boots its newest disk; Amp runs `.agents/resume`; the next pause starts a new chain |
| A memory snapshot won't restore, or the restored sandbox exits | Boots the newest disk and notes it in the setup log |
| A sandbox dies (OOM, host failure) | The maintenance pass saved its disk at most 15 minutes earlier; the next spawn boots that. Memory snapshots rule out Modal's exit snapshots |
| An orb runs close to Modal's 24-hour sandbox limit | The maintenance pass moves it into a new sandbox through a memory snapshot (`ORBS_ROTATE_AFTER`, 23 hours). If that fails it stays paused, and Amp's next spawn restores it |
| A sandbox runs that no record claims, or that its record marks paused | The maintenance pass saves its disk and stops it |
| An orb's disk image or project snapshot image is gone | Starts from the next best image and notes it in the setup log |
| The orb type isn't in `modal/orb-types`, or `MAX_RUNNING_ORBS` (default 10) orbs are running | Fails the spawn with exit 3 and explains why |
| Modal can't schedule the sandbox | Fails the spawn with exit 3 and suggests a smaller type |
| The provider container dies or is preempted | `keepalive` starts another within 5 minutes; Amp retries jobs, and every job is idempotent |

**A memory snapshot needs the image its sandbox booted from.** Deleting that image makes restoring the snapshot exit immediately, though files of newer images made from it survive. Each record retains its orb's boot image as long as its memory chain needs it. An orb created from a project snapshot boots from the pool's image; if the pool prunes it while the orb's chain still needs it, the orb falls back to booting its disk.

`modal/verify.py` verifies all of this on its own app (`amp-orbs-verify`, cleaned up at the end) in about 6 minutes for a few cents. Run it in a dedicated test environment (separate from any live provider's environment) after changing `modal/dispatch.py`:

```sh
MODAL_ENVIRONMENT=<verify-env> python modal/verify.py [case...]
```

## Orb types

`modal/orb-types` maps Amp's built-in `a1` sizes to Modal CPU cores (1 Modal core = 2 vCPUs) and memory. Omitting `ORB_TYPE` defaults to `medium`.

| Type | Limit (cores / GiB) | Request (cores / GiB) | Amp-hosted equivalent |
|---|---|---|---|
| `small` | 1 core, 4 GiB | 0.5 core, 2 GiB | `a1.small` |
| `medium` (default) | 2 cores, 8 GiB | 1 core, 4 GiB | `a1.medium` |
| `large` | 4 cores, 16 GiB | 2 cores, 8 GiB | `a1.large` |
| `xxlarge` | 8 cores, 32 GiB | 4 cores, 16 GiB | `a1.xxlarge` |
| `3xlarge` | 8 cores, 44 GiB | 4 cores, 22 GiB | `a1.3xlarge` |

## Set up a provider

Requires Modal credentials on the deploying machine (`modal token new`) and Python 3 with `modal` 1.7 (`pip install modal==1.7.0`). Works for both personal and workspace Amp orb providers.

1. Create a dedicated Modal environment for this provider if you don't already have one: `modal environment create <env>`.
2. Create the provider in Amp: open personal **Settings → Orbs → Add Provider**, or (as a workspace admin) **Workspace Settings → Orbs → Add Orb Provider**, name it, and copy the `aop_live_…` token (shown once).
3. Store the token directly in a Modal Secret without writing it to a file, either in the Modal dashboard's **Secrets** panel (environment `<env>`, name `amp-orbs-<name>-token`, key `AMP_ORB_PROVIDER_TOKEN`) or via CLI:
   ```sh
   modal secret create -e <env> amp-orbs-<name>-token AMP_ORB_PROVIDER_TOKEN=...
   ```
   Choose `<name>` using lowercase letters, digits, and hyphens (up to 40 characters).
4. In the provider's **Edit** dialog on ampcode.com, add the orb types `small`, `medium`, `large`, `xxlarge`, and `3xlarge` with `medium` as the default, enable **Idle Orb Cleanup** (7 days, matching Modal's memory snapshot lifetime), and optionally enable **Public Portals** (orbs reach only the public internet, so a public portal exposes only what runs inside the orb).
5. Deploy:
   ```sh
   ORBS_PROVIDER=<name> modal deploy -e <env> modal/app.py
   ```
   `keepalive` starts the provider within 5 minutes.

## Operate

| Task | Command |
|---|---|
| Check provider status | `ORBS_PROVIDER=<name> MODAL_ENVIRONMENT=<env> python modal/app.py status` |
| Restart after a redeploy (redeploying doesn't restart a running call) | `ORBS_PROVIDER=<name> MODAL_ENVIRONMENT=<env> python modal/app.py restart` (`keepalive` starts the new one within 5 minutes) |
| Logs | Modal dashboard → app `amp-orbs-<name>` → function `provider`. Spawn output also appears in the thread's setup log |
| List running orbs | `modal container list -e <env>` doesn't list sandboxes; use the Modal dashboard's **Sandboxes** tab, tagged `orb=<ORB_ID>` |
| Stop provider | `modal app stop -e <env> amp-orbs-<name>` (running orbs stop with their last saved disk) |

## Costs

Modal bills sandboxes at $0.1419 per core-hour and $0.0240 per GiB-hour, by the second, on the larger of request and actual use. A `medium` orb costs $0.24/hour at its request and up to $0.48/hour at its limit. The provider container (0.125 cores, 0.5 GiB) is preemptible and costs about $7/month; if preempted, Modal or `keepalive` restarts it and Amp retries any in-flight job. Paused orbs incur only snapshot storage (not publicly priced by Modal). Amp charges nothing for self-hosted orbs on Hobby, Individual, and Teams plans.

## Known gaps

- **Memory snapshots are an alpha Modal feature**, and Modal's docs state that the VM runtime doesn't support them; they have worked in testing here. If Modal withdraws them, pauses fall back to keeping disk only.
- **Verified on real threads**: bootstrap connection, Docker, portals (including `/etc/hosts` hairpin preservation), Desktop with Chrome, and idle pause + memory resume with processes, running services, and portals intact. Not yet verified on a real thread outside `modal/verify.py`: Terminal, a project snapshot built from a real `.agents/setup`, and the 23-hour rotation.
- **PID 1 is Modal's `runch-agent`, which doesn't reap orphans.** `dockerd` and the bootstrap run under `tini -s` (copied into each orb from Debian's `tini-static` in the provider image), which reaps their orphans during normal use. One known unfixed quirk remains: each memory resume leaves behind one defunct `tini` zombie (`PPID 1`), because `spawn` starts a replacement bootstrap under a new `tini` while the restored bootstrap exits.
- **Modal rewrites `/etc/hosts`** on every memory restore and disk boot. Each disk save stores a copy in `/var/lib/amp-orbs/hosts`, and `spawn` restores missing lines such as Amp's portal hairpin block.
- **No access to private networks.** Orbs reach public addresses only; Modal drops private and metadata addresses silently, so blocked connections wait until timeout.
- **Orphaned snapshots.** Memory snapshots cannot be deleted explicitly (they expire after 7 days), and a disk snapshot taken right before the provider dies (before its record is written) remains on Modal because Modal has no API to list filesystem snapshots.
