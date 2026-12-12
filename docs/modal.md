# Amp orbs on Modal: `modal/`

`modal/` is a second backend: an Amp orb provider that runs on [Modal](https://modal.com) instead of
this Mac. Each orb is a VM-runtime Modal Sandbox started from Amp's x64 orb image. A pause saves the
orb's disk and its memory, so a waking orb keeps its processes for up to a week and its files until it
is deleted. Nothing in `provider/`, `golden/`, `netproxy/` or `launchd/` is shared or changed.

The design, and the spikes behind it, are in the [Modal orb provider proposal](https://ampcode.com/artifacts/modal-orb-provider-proposal-acd89154-b2cf-4557-963f-b60bcf73e478).

## How it fits together

| Piece | Runs on | What it does |
|---|---|---|
| `modal/app.py` | Modal, app `amp-orbs-<name>` | `provider`: `amp orb provider modal/dispatch.py` in one container, for up to 24 hours, plus a maintenance pass every 15 minutes. `keepalive`: a cron every 5 minutes that starts `provider` when no call of it runs |
| `modal/dispatch.py` | the provider's container, once per job | Spawns, pauses and deletes orb sandboxes (below) |
| `modal/orb-types` | (data) | Amp's sizes as Modal cores and memory |
| `modal/verify.py` | any machine with Modal credentials | Checks the lifecycle and its failures on an app of its own |

Per provider, in its Modal environment: the app `amp-orbs-<name>`, the Secret `amp-orbs-<name>-token`
(key `AMP_ORB_PROVIDER_TOKEN`), the Volume `amp-orbs-<name>-state` (one JSON record per orb and per
project snapshot, and `base.json`), and the Dict `amp-orbs-<name>-provider` (the running provider call).
Give each provider its own Modal environment: two providers that pin the same Amp image in one
environment may get one Modal image, which either could delete.

### Amp's jobs, as Modal calls

| Amp | modal/dispatch.py |
|---|---|
| Orb `ORB_ID` | While it runs, a sandbox named `ORB_ID`, with memory snapshots enabled |
| `spawn`, new | A sandbox from the project snapshot if the pool has it, else from Amp's image as pinned (below); then start Docker and the bootstrap |
| `spawn`, paused | Restore its memory snapshot while it has an hour left, else boot its newest disk image; then restart the bootstrap |
| `pause` | A filesystem snapshot (the disk, kept until delete), then a memory snapshot, which ends the sandbox |
| `pause` with `ORB_SNAPSHOT_ID` | Also boots the new disk in a second sandbox, scrubs the thread's credentials, and saves that as the project snapshot; the pool keeps 25 (`KEEP_SNAPSHOTS`) |
| `delete` | Terminate, delete its disk images and its record. Memory snapshots can't be deleted; they expire |
| `ORB_TYPE` | `modal/orb-types`: the type is the limit, half of it the request (Modal bills the larger of request and use) |

Modal sandboxes don't run systemd, so spawn does what the image's units would: it points Docker at
the cgroupfs driver, starts `dockerd` with its socket open to `user` (as on vmpal-mini), and starts
`amp orb bootstrap` detached, as `user`, with `ORB_TOKEN` and `AMP_URL` in its environment only.

### Amp's image, pinned by digest

Modal pulls an image tag once and keeps that copy, so `amp-orb:latest` would stay at its first pull.
Every 6 hours the maintenance pass reads Amp's image from its registry and pins a new digest in
`base.json`, and Modal pulls it then rather than at a spawn, when either:

- **Amp changed the orb runtime**: a build step, the ENV, or the files of a `COPY` layer (the
  Desktop stack, helper scripts, git). Not the `amp` binary, which changes with every release and
  which an orb updates as it starts. Amp's builders stamp new timestamps, so the same files arrive in
  new layer digests several times a day; the check compares the files, as `golden/fetch-upstream.py` does.
- **The pinned image is 7 days old**, which brings the packages Amp updates without changing its build
  steps, such as Debian's, within a week.

A replaced image is deleted 8 days later, once no memory snapshot can need it. Disks and project
snapshots made from it keep working. A spawn with an `ORB_IMAGE` other than Amp's uses that image as is.

### When something goes wrong

| What happens | What the provider does |
|---|---|
| An orb's memory chain is within an hour of Modal's 7-day expiry | Boots its newest disk; Amp runs `.agents/resume`; the next pause starts a new chain |
| A memory snapshot won't restore, or the restored sandbox exits | Boots the newest disk and says so in the setup log |
| A sandbox dies (OOM, host failure) | The maintenance pass saved its disk at most 15 minutes before; the next spawn boots that. Memory snapshots rule out Modal's exit snapshots |
| An orb runs close to Modal's 24-hour sandbox limit | The maintenance pass moves it into a new sandbox through a memory snapshot (`ORBS_ROTATE_AFTER`, 23 hours). If that fails it stays paused, and Amp's next spawn restores it |
| A sandbox runs that no record claims, or that its record calls paused | The maintenance pass saves its disk and stops it |
| An orb's disk image or project snapshot image is gone | Starts from the next best image and says so in the setup log |
| The orb type isn't in `modal/orb-types`, or `MAX_RUNNING_ORBS` (10) orbs run | Fails the spawn with exit 3 and says why |
| Modal can't schedule the sandbox | Fails the spawn with exit 3 and suggests a smaller type |
| The provider container dies | `keepalive` starts another within 5 minutes; Amp retries the jobs, and every job is idempotent |

**A memory snapshot needs the image its sandbox booted from.** Deleting that image makes the
snapshot's restore exit at once, though files of newer images made from it survive. Each record keeps
its orb's boot image as long as its memory chain needs it. An orb created from a project snapshot
boots from the pool's image: if the pool prunes it while the orb's chain needs it, the orb boots from
its disk instead.

`modal/verify.py` checks all of this on its own app (`amp-orbs-verify`, deleted at the end) in about
6 minutes, for a few cents. Run it after changing `dispatch.py`:

```sh
MODAL_ENVIRONMENT=dev-sandbox python modal/verify.py [case...]
```

## Set up a provider

Needs Modal credentials on the deploying machine (`modal token new`) and Python with `modal` 1.7.

1. A workspace admin opens the workspace's **Settings → Orbs**, clicks **Add Orb Provider**, names it,
   and copies the `aop_live_…` token, shown once.
2. They store it straight into a Modal Secret without writing it to a file, in the Modal dashboard's
   **Secrets** panel (environment `<env>`, name `amp-orbs-<name>-token`, key `AMP_ORB_PROVIDER_TOKEN`),
   or with `modal secret create -e <env> amp-orbs-<name>-token AMP_ORB_PROVIDER_TOKEN=...`.
3. In the provider's **Edit** dialog they add the orb types `small`, `medium`, `large`, `xxlarge` and
   `3xlarge`, with `medium` as the default, and turn on **Idle Orb Cleanup** (7 days, as long as a
   memory snapshot lasts) and **Public Portals** (orbs reach only the public internet, so a public
   portal exposes only what runs in the orb).
4. Deploy: `ORBS_PROVIDER=<name> modal deploy -e <env> modal/app.py`. `keepalive` starts the provider
   within 5 minutes.

## Operate

| Task | Command |
|---|---|
| Is the provider running? | `ORBS_PROVIDER=<name> MODAL_ENVIRONMENT=<env> python modal/app.py status` |
| Restart it (after a redeploy, which doesn't restart a running one) | `... python modal/app.py restart`; `keepalive` starts the new one within 5 minutes |
| Logs | Modal dashboard, app `amp-orbs-<name>`, function `provider`. Spawn output also shows in the thread's setup log |
| Orbs | `modal container list -e <env>` doesn't list sandboxes; use the dashboard's Sandboxes tab, tagged `orb=<ORB_ID>` |
| Stop it | `modal app stop -e <env> amp-orbs-<name>`: running orbs end with their last saved disk |

## Costs

Modal bills sandboxes at $0.1419 per core-hour and $0.0240 per GiB-hour, by the second, on the larger
of request and use. A medium orb costs $0.24 an hour at its request and up to $0.48 at its limit. The
provider container (0.125 cores, 0.5 GiB) is preemptible and costs about $7 a month; a preemption
stops it for a moment, Modal or `keepalive` starts it again, and Amp retries any job it held. Paused orbs cost
only their snapshots' storage, which Modal doesn't price publicly. Amp charges nothing for self-hosted
orbs on Hobby, Individual and Teams plans.

## Known gaps

- **Memory snapshots are an alpha Modal feature**, and Modal's docs say the VM runtime doesn't support
  them; they worked in every test here. If Modal withdraws them, pauses keep the disk only.
- **Tested with a real thread on AlmostProd**: the bootstrap's connection, Docker, portals, the Desktop,
  and a pause and memory resume in which processes, a running service and its portal survived. Not yet:
  Terminal, a project snapshot from a real `.agents/setup`, and the 23-hour move outside the verifier.
- **PID 1 is Modal's `runch-agent`, which doesn't reap orphans.** dockerd and the bootstrap start under
  `tini -s`, which spawn copies into each orb from the provider's image (Debian's `tini-static`) and
  which reaps their orphans. Processes started outside them, such as a bootstrap a resume replaces, still
  leave zombies.
- **Modal rewrites `/etc/hosts`** on every memory restore and disk boot. Each disk save keeps a copy in
  `/var/lib/amp-orbs/hosts`, and spawn adds back its missing lines, such as Amp's portal hairpin.
- **No access to private networks**: orbs reach public addresses only, and Modal drops private and
  metadata addresses silently, so a blocked connection waits for its timeout.
- **Leaks**: memory snapshots can't be deleted (they expire after 7 days), and a disk snapshot taken
  just before the provider dies, before its record is written, stays, because Modal can't list them.
