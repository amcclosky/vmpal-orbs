# vmpal-mini: Amp orbs as VMPal VMs on this Mac

vmpal-mini is a self-hosted [Amp orb provider](https://ampcode.com/docs/orbs/self-hosted). Each Amp
orb is a full Linux VM in VMPal, cloned from a golden VM built to match Amp's own orb image. An orb
reaches the internet only through vmpal-netproxy, which refuses this Mac, the LAN and Tailscale.

What a VM gives an orb that a container can't: a real kernel, systemd as PID 1, a Docker daemon, and
memory kept across pause and resume.

`modal/` is a second, separate backend: the same kind of provider running on Modal, with orbs as
VM-runtime Modal Sandboxes that keep memory and disk across a pause. It shares nothing with the Mac's
providers; see [docs/modal.md](docs/modal.md). The rest of this README is about the Mac.

## How it fits together

| Piece | Runs on | What it does |
|---|---|---|
| `provider/run.sh` | Mac, one launchd agent per provider token ([below](#several-providers-on-this-mac)) | Runs `amp orb provider provider/dispatch.sh` with that provider's token |
| `provider/dispatch.sh` | Mac, once per job | Spawns, pauses and deletes orb VMs (below) |
| `provider/orb-types` | (data) | Amp's orb sizes as CPUs and memory |
| `netproxy/` | Mac, launchd agent `com.amcclosky.vmpal-orbs.netproxy` | The orbs' only network: a gVisor stack per orb that forwards only to public internet addresses ([docs/network.md](docs/network.md)) |
| `golden/` | Mac, builds a VM | Builds the golden VM from Debian 13 and Amp's image, guest network included ([docs/golden.md](docs/golden.md)) |
| `launchd/` | Mac | The agents' plists and `install.sh` |
| `runner/` | Mac, makes VMs | A macOS VM that runs an Amp runner for macOS and iOS work, outside the provider; `build-golden.sh` builds its golden ([docs/mac-runner.md](docs/mac-runner.md)) |
| `tools/orb-inventory.sh` | in an orb | Prints a comparable inventory of an orb ([docs/hosted-comparison.md](docs/hosted-comparison.md)) |
| `orb-lifecycle-test/` | (separate repo) | A test project with `.agents/setup`, a service and a portal |

### Amp's jobs, as VMPal operations

| Amp | vmpal-mini |
|---|---|
| Orb `ORB_ID` | A VM named `$ORB_ID` (`amp-<thread id without T->`), an APFS clone of the golden VM |
| `spawn`, new | Clone, set CPUs and memory for `ORB_TYPE`, start (if this Mac has room), set the hostname, start Amp's `amp-headless-bootstrap.service` with `ORB_TOKEN` |
| `spawn`, existing | Start it (a suspended VM resumes with its memory), restart the bootstrap |
| `pause` | `vmpal suspend`: memory and disk kept, processes survive |
| `pause` with `ORB_SNAPSHOT_ID` | Seal (credentials and machine identity removed), shut down, clone to `orb-snap-<id>` (`orb-snap.<name>-<id>` for another provider); each provider keeps its 25 most recently used (saved or spawned from) |
| `spawn` with `ORB_SNAPSHOT_ID` | Clone from `orb-snap-<id>` instead of the golden |
| `delete` | `vmpal delete --force --permanently` |
| `ORB_IMAGE` | Every image maps to the arm64 golden (`DEFAULT_GOLDEN`, or `~/.config/vmpal-orbs/goldens`) |

### When a job goes wrong

| What happens | What the provider does |
|---|---|
| A suspended orb's saved session won't restore (damaged, or macOS updated since) | Discards it (`vmpal stop --force`) and boots the orb afresh from its disk; Amp runs `.agents/resume` |
| A resumed orb has no network (orbs cloned before `orb-golden-20261210b`: a suspend drops gvforwarder's vsock link, and its redial makes a tap0 netproxy ignores) | Restarts gvforwarder in the orb |
| A running orb can't run commands | Restarts it |
| `vmpal suspend` fails, or its saved memory would leave less than `MIN_FREE_DISK_GB` free | Shuts the orb down instead, disk kept, and says so |
| This Mac has less than `MIN_FREE_DISK_GB` (20 GB) free | Fails a new orb with exit 3 and says what to delete; existing orbs still start |
| VMPal shuts an orb down instead of suspending it (GPU on) | Says the memory was lost, not "memory kept" |
| A project snapshot isn't on this Mac | Starts from the golden; Amp runs `.agents/setup` |
| A project snapshot was made from another golden, or the golden was rebuilt since (`~/.config/vmpal-orbs/lineage/` records each orb's and snapshot's golden and its disk's time) | Deletes the snapshot and says so in the thread's setup log; starts from the golden, Amp runs `.agents/setup` and saves a new snapshot |
| The golden is missing or not shut down; a clone, seal or delete fails; netproxy is down; the bootstrap doesn't start | Fails the job with `error: <what went wrong>. <what to do>`, leaving no half-made orb: a new orb whose spawn fails after its clone (no room, no network, no bootstrap) is deleted |
| A snapshot pause of a suspended orb, with no room on this Mac to boot it for sealing | Fails the pause with exit 3 and says why; the orb stays suspended, and Amp retries |

`provider/verify-lifecycle.sh` checks the normal lifecycle and these failures, on VMs of its own
(`vmpal-verify-*`, deleted at the end) in about 3 minutes: a damaged saved session, a lost network,
a failed suspend, a GPU orb, a missing snapshot, a snapshot pause with no room, another job holding
the snapshots lock, a missing golden, a running golden, a failed clone, a spawn that fails after its
clone, a nearly full disk, log rotation, a failed seal, bootstrap or delete, a stuck running orb,
netproxy being down, pruning the least recently used snapshot, two providers' separate snapshot
pools, and the 25-snapshot default. It never touches other VMs, the
real logs or the real netproxy, and prunes only its own snapshots. Run it after changing
`dispatch.sh` or the golden.

Every job is idempotent and holds a per-orb lock, so Amp's retries are safe. Measured: a new orb
spawns in 5 to 6 s, a resume takes about 10 s, a snapshot pause 2 to 3 s, a delete 1 s. Amp allows 5
minutes (10 for a snapshot pause).

## Orb types and this Mac's limits

`provider/orb-types` has three types, the same sizes as Amp's built-in a1.small, a1.medium and
a1.large. No `ORB_TYPE` means medium.

| Type | vmpal-mini | Amp-hosted equivalent |
|---|---|---|
| small | 2 CPUs, 4 GB (VMPal's smallest VM) | a1.small |
| medium (default) | 4 CPUs, 8 GB | a1.medium |
| large | 8 CPUs, 16 GB | a1.large |

Any other type fails with the list of types this Mac runs. Amp's a1.xxlarge and a1.3xlarge (16 CPUs,
32 or 44 GB) don't fit this Mac.

Disk is 64 GB per orb (the guest sees 57.6 GB), where Amp-hosted orbs have 60 GB.

Amp sends `delete` when a thread is deleted, never when it's archived. **Idle Orb Cleanup** is on for
vmpal-mini (Amp's **Settings → Orbs**, Edit), so Amp also deletes an orb once its thread, archived or
not, has been idle for the days set there. Until then every orb keeps its disk, and a suspended one
also keeps its memory on disk (`state.vzvmsave`, up to its memory size). The provider keeps
`MIN_FREE_DISK_GB` (default 20) free: below it no new orb starts, and a pause shuts the orb down
instead of saving its memory.

This Mac has 12 CPUs and 32 GB. Every start, fresh or resumed, counts what all running VMs use (orbs,
golden builds, the user's own VMs) and fails with a clear message when the total would pass **12 CPUs
or 24 GB**, leaving 8 GB for macOS. That allows three medium orbs at once, or six small.
Suspended orbs use no memory and don't count. `MAX_ORB_CPUS` and `MAX_ORB_MEMORY_GB` in
`provider/run.sh`'s environment change the limits.

Amp only sends a type the provider lists. Add the three names in Amp's **Settings → Orbs**, on
vmpal-mini's Edit dialog; Amp's API can't set them.

## Set up this Mac

```sh
brew install go                      # netproxy's build
netproxy/build.sh                    # vmpal-netproxy (Mac) and gvforwarder (guest), tests first
golden/build.sh orb-golden-<date> --create   # about 15 minutes; see docs/golden.md
# the provider token from Amp's Settings → Orbs, in ~/.config/vmpal-orbs/provider-token (mode 600)
launchd/install.sh                   # netproxy and every provider; re-run after changing a plist or the netproxy build
```

`provider/run.sh` sets `DEFAULT_GOLDEN`. Test a new golden on real threads before pointing it there
([docs/golden.md](docs/golden.md#test-a-golden-on-real-threads)).

## Operate

| Task | Command |
|---|---|
| Health | `provider/status.sh` (below) |
| Agent detail | `launchctl print gui/$(id -u)/com.amcclosky.vmpal-orbs.provider` (`.provider.<name>` for another provider, `.netproxy`) |
| Restart | `launchctl kickstart -k gui/$(id -u)/com.amcclosky.vmpal-orbs.provider` (likewise) |
| Stop | `launchctl bootout gui/$(id -u)/com.amcclosky.vmpal-orbs.provider` (likewise) |
| Logs | `~/Library/Logs/vmpal-orbs/provider.log` (`provider.<name>.log` for another provider), `~/Library/Logs/vmpal-orbs/netproxy.log`; each job moves one past 10 MB (`LOG_MAX_MB`) to `<log>.1` |
| VMs | `/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli list` |

`provider/status.sh` shows this Mac's health in about a second, and only reads. It covers every
provider's agent, netproxy's agent and socket, the CPUs and memory running VMs use against `MAX_ORB_CPUS` and
`MAX_ORB_MEMORY_GB`, free disk against `MIN_FREE_DISK_GB`, running and suspended orbs, project
snapshots, and the latest warnings and errors in every provider's log and netproxy's. `--check-upstream` also runs
`golden/fetch-upstream.py --check`, which says whether Amp changed its orb runtime since the golden's
fetch. A line marked PROBLEM needs a look, and the script then exits 1. It reads the limits from the
environment, like `dispatch.sh`, so pass the provider's values if you changed them.

Run one `amp orb provider` per token: two on the same token each start their own orbs. Each provider
updates amp and restarts itself. Restarting netproxy cuts every orb's connections for a few seconds; the orbs
reconnect on their own, except those cloned before `orb-golden-20261210b` ([docs/network.md](docs/network.md#operate)).

Never print a provider token (`~/.config/vmpal-orbs/provider-token`, `providers/*.token`).

## Several providers on this Mac

This Mac serves several Amp orb providers at once, such as the personal vmpal-mini and one for
another account or workspace: one `amp orb provider` per provider token, each its own launchd agent
and log (`provider/providers.sh`). vmpal-mini keeps the paths it had before there were others.

| Provider | Token (mode 600) | launchd agent | Log | Project snapshots |
|---|---|---|---|---|
| vmpal-mini | `~/.config/vmpal-orbs/provider-token` | `com.amcclosky.vmpal-orbs.provider` | `provider.log` | `orb-snap-<id>` |
| `<name>` | `~/.config/vmpal-orbs/providers/<name>.token` | `com.amcclosky.vmpal-orbs.provider.<name>` | `provider.<name>.log` | `orb-snap.<name>-<id>` |

Each provider has its own pool of project snapshots and keeps its 25 most recently used
(`KEEP_SNAPSHOTS`), so one account's snapshots never evict, or serve, another's. A snapshot takes
about 5 GB, so two full pools take about 260 GB of this Mac's 926 GB disk (648 GB free when this was
set), well clear of the disk guard. Orbs are named after their thread, so two providers' orbs never
share a name, a lock or a lineage file.

They share everything else, because it belongs to this Mac: `dispatch.sh`, the golden, the CPU and
memory limits (every running VM counts, whichever provider started it), the disk guard and netproxy.

To add one, named `<name>` here:

1. Create the provider in Amp as the account it serves: **Add Provider** in that account's personal
   **Settings → Orbs**, or **Add Orb Provider** in a workspace's (a workspace admin), and save the
   `aop_live_…` token, shown once, in `~/.config/vmpal-orbs/providers/<name>.token`, mode 600.
2. `launchd/install.sh provider:<name>` starts its agent and leaves the others running.
3. Add the orb types small, medium and large in its **Edit** dialog, as for vmpal-mini.

To remove one: `launchctl bootout gui/$(id -u)/com.amcclosky.vmpal-orbs.provider.<name>`, then
delete its plist in `~/Library/LaunchAgents` and its token.

## Known gaps

- **One Mac, no failover.** Project snapshots live only here.
- **Nothing runs after this Mac restarts until someone logs in.** netproxy and the providers are
  LaunchAgents in the user's session (`RunAtLoad`, `KeepAlive`), and this Mac has FileVault on, so
  it waits at the unlock screen and can't log in by itself. A login starts them again.
- **A snapshot pause loses that orb's memory.** VMPal clones only a shut-down VM. Only the pause that
  saves a project snapshot pays this; Amp then runs `.agents/resume`.
- **The golden is Debian 13 with Amp's image's pieces**, where Amp's image is Debian 12. Amp's smoke
  test passes; `golden/fetch-upstream.py --check` says when Amp's image changes.
- **Amp-hosted orbs set no MemoryHigh; Amp's bootstrap gives self-hosted ones one.** The golden
  overrides it, so a runaway command is OOM-killed instead of throttled forever.
- **No IPv6 and no ping** from orbs (netproxy forwards IPv4 TCP and UDP).
- Don't test with `amp threads continue -x`: it runs on the local executor, not in the orb. Wake orb
  threads from the web app or with a message.

History: [docs/history.md](docs/history.md).
