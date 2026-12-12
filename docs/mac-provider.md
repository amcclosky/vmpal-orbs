# Mac Linux orb provider (`provider/`)

morbs runs self-hosted [Amp orb providers](https://ampcode.com/docs/orbs/self-hosted) on an Apple Silicon Mac using [VMPal](https://vmpal.app). Each Amp orb is a full arm64 Linux VM cloned from a golden VM built to match Amp's own orb image. Orbs reach the internet only through `vmpal-netproxy`, which refuses the host Mac, its LAN, and Tailscale.

A full VM gives an orb what a container can't: a real kernel, systemd as PID 1, a Docker daemon, and memory kept across pause and resume.

## How it fits together

| Piece | Runs on | What it does |
|---|---|---|
| `provider/run.sh` | Mac, one launchd agent per provider token ([below](#several-providers-on-one-mac)) | Runs `amp orb provider provider/dispatch.sh` with that provider's token |
| `provider/dispatch.sh` | Mac, once per job | Spawns, pauses, and deletes orb VMs ([below](#amps-jobs-as-vmpal-operations)) |
| `provider/orb-types` | Data | Amp's orb sizes as CPUs and memory |
| `netproxy/` | Mac, launchd agent `com.amcclosky.vmpal-orbs.netproxy` | The orbs' only network: a gVisor stack per orb that forwards only to public internet addresses ([network.md](network.md)) |
| `golden/` | Mac, builds a VM | Builds the golden VM from Debian 13 and Amp's image, guest network included ([golden.md](golden.md)) |
| `launchd/` | Mac | The launchd agent plists and `install.sh` |
| `tools/orb-inventory.sh` | In an orb | Prints a comparable inventory of an orb ([hosted-comparison.md](hosted-comparison.md)) |
| `tools/orb-check.sh` | In an orb | Runs readiness and network-isolation checks inside an orb |

## Amp's jobs, as VMPal operations

| Amp | Mac provider |
|---|---|
| Orb `ORB_ID` | A VM named `$ORB_ID` (`amp-<thread id without T->`), an APFS clone of the golden VM |
| `spawn`, new | Clone, set CPUs and memory for `ORB_TYPE`, start (if the Mac has room), set the hostname, start Amp's `amp-headless-bootstrap.service` with `ORB_TOKEN` |
| `spawn`, existing | Start it (a suspended VM resumes with its memory), restart the bootstrap |
| `pause` | `vmpal suspend`: memory and disk kept, processes survive |
| `pause` with `ORB_SNAPSHOT_ID` | Seal (credentials and machine identity removed), shut down, clone to `orb-snap.<name>-<id>` (or `orb-snap-<id>` for the legacy default provider); each provider keeps its 25 most recently used (saved or spawned from) |
| `spawn` with `ORB_SNAPSHOT_ID` | Clone from the provider's project snapshot instead of the golden |
| `delete` | `vmpal delete --force --permanently` |
| `ORB_IMAGE` | Every image maps to the arm64 golden (`DEFAULT_GOLDEN`, or `~/.config/vmpal-orbs/goldens`) |

## When a job goes wrong

| What happens | What the provider does |
|---|---|
| A suspended orb's saved session won't restore (damaged, or macOS updated since) | Discards it (`vmpal stop --force`) and boots the orb afresh from its disk; Amp runs `.agents/resume` |
| A resumed orb has no network (orbs cloned before `orb-golden-20261210b`: a suspend drops `gvforwarder`'s vsock link, and its redial makes a `tap0` netproxy ignores) | Restarts `gvforwarder` in the orb |
| A running orb can't run commands | Restarts it |
| `vmpal suspend` fails, or its saved memory would leave less than `MIN_FREE_DISK_GB` free | Shuts the orb down instead, disk kept, and says so |
| The Mac has less than `MIN_FREE_DISK_GB` (20 GB) free | Fails a new orb with exit 3 and says what to delete; existing orbs still start |
| VMPal shuts an orb down instead of suspending it (GPU on) | Reports that memory was lost, not "memory kept" |
| A project snapshot isn't on the Mac | Starts from the golden; Amp runs `.agents/setup` |
| A project snapshot was made from another golden, or the golden was rebuilt since (`~/.config/vmpal-orbs/lineage/` records each orb's and snapshot's golden and disk timestamp) | Deletes the snapshot and says so in the thread's setup log; starts from the golden, Amp runs `.agents/setup` and saves a new snapshot |
| The golden is missing or not shut down; a clone, seal, or delete fails; netproxy is down; the bootstrap doesn't start | Fails the job with `error: <what went wrong>. <what to do>`, leaving no half-made orb: a new orb whose spawn fails after its clone (no room, no network, no bootstrap) is deleted |
| A snapshot pause of a suspended orb, with no room on the Mac to boot it for sealing | Fails the pause with exit 3 and says why; the orb stays suspended, and Amp retries |

`provider/verify-lifecycle.sh` checks the normal lifecycle and these failures on its own VMs (`vmpal-verify-*`, deleted at the end) in about 3 minutes: a damaged saved session, a lost network, a failed suspend, a GPU orb, a missing snapshot, a snapshot pause with no room, another job holding the snapshots lock, a missing golden, a running golden, a failed clone, a spawn that fails after its clone, a nearly full disk, log rotation, a failed seal, bootstrap, or delete, a stuck running orb, netproxy being down, pruning the least recently used snapshot, two providers' separate snapshot pools, and the 25-snapshot default. It never touches other VMs, the real logs, or the real netproxy, and prunes only its own snapshots. Run it after changing `dispatch.sh` or the golden.

Every job is idempotent and holds a per-orb lock, so Amp's retries are safe. Typical timing on Apple Silicon: a new orb spawns in 5 to 6 s, a resume takes about 10 s, a snapshot pause 2 to 3 s, and a delete 1 s. Amp allows 5 minutes (10 for a snapshot pause).

## Orb types and Mac limits

`provider/orb-types` defines three types matching Amp's built-in `a1.small`, `a1.medium`, and `a1.large`. Omitting `ORB_TYPE` defaults to `medium`.

| Type | Mac provider | Amp-hosted equivalent |
|---|---|---|
| `small` | 2 CPUs, 4 GB (VMPal's smallest VM) | `a1.small` |
| `medium` (default) | 4 CPUs, 8 GB | `a1.medium` |
| `large` | 8 CPUs, 16 GB | `a1.large` |

Any other type fails with the list of types configured in `provider/orb-types`. You can add larger sizes (such as `xxlarge` or `3xlarge`) if your Mac has enough CPUs and RAM.

Disk is 64 GB per orb (the guest sees 57.6 GB), compared to 60 GB on Amp-hosted orbs.

Amp sends `delete` when a thread is deleted, never when it is archived. Turn on **Idle Orb Cleanup** on your provider in Amp's **Settings → Orbs** (**Edit**), so Amp deletes an orb once its thread (archived or not) has been idle for the configured number of days. Until then every orb keeps its disk, and a suspended orb also keeps its memory on disk (`state.vzvmsave`, up to its memory size). The provider keeps `MIN_FREE_DISK_GB` (default `20`) free: below that threshold no new orb starts, and a pause shuts the orb down instead of saving its memory.

Every start (fresh or resumed) counts what all running VMs use (orbs, golden builds, your own VMs) and fails with a clear message when the total would exceed `MAX_ORB_CPUS` or `MAX_ORB_MEMORY_GB`. The defaults are **12 CPUs and 24 GB**, tuned for a 12-CPU, 32 GB Mac (leaving 8 GB for macOS, enough for three `medium` orbs or six `small` orbs at once). Suspended orbs use no memory and don't count. Override `MAX_ORB_CPUS`, `MAX_ORB_MEMORY_GB`, `MIN_FREE_DISK_GB`, or `KEEP_SNAPSHOTS` in `provider/run.sh` to match your Mac.

Amp only sends orb types that are listed on the provider. Add the type names (`small`, `medium`, `large`) in Amp's **Settings → Orbs**, in the provider's **Edit** dialog; Amp's API cannot set them.

## Manual setup

Install [VMPal](https://vmpal.app), the [Amp CLI](https://ampcode.com/install), and Go (`brew install go`), then run:

```sh
netproxy/build.sh                             # builds vmpal-netproxy (Mac) and gvforwarder (guest); runs filter tests first
golden/build.sh orb-golden-<date> --create    # about 15 minutes; see docs/golden.md
```

Update `DEFAULT_GOLDEN` (and `MAX_ORB_CPUS` / `MAX_ORB_MEMORY_GB` if needed) in `provider/run.sh`, save your Amp provider token (`aop_live_…`) to `~/.config/vmpal-orbs/providers/<name>.token` with mode `600`, and install the launchd agents:

```sh
mkdir -p ~/.config/vmpal-orbs/providers
chmod 700 ~/.config/vmpal-orbs ~/.config/vmpal-orbs/providers
# write your token to ~/.config/vmpal-orbs/providers/<name>.token (chmod 600)

launchd/install.sh                            # installs netproxy and every provider with a token
```

Re-run `launchd/install.sh` after changing a plist or adding a provider. Test a new golden on real threads before pointing `DEFAULT_GOLDEN` at it ([golden.md](golden.md#test-a-golden-on-real-threads)).

## Operate

| Task | Command |
|---|---|
| Health check | `provider/status.sh` (details below) |
| Agent detail | `launchctl print gui/$(id -u)/com.amcclosky.vmpal-orbs.provider.<name>` (or `.provider` for the legacy default, `.netproxy` for netproxy) |
| Restart | `launchctl kickstart -k gui/$(id -u)/com.amcclosky.vmpal-orbs.provider.<name>` (likewise) |
| Stop | `launchctl bootout gui/$(id -u)/com.amcclosky.vmpal-orbs.provider.<name>` (likewise) |
| Logs | `~/Library/Logs/vmpal-orbs/provider.<name>.log` (`provider.log` for the legacy default), `~/Library/Logs/vmpal-orbs/netproxy.log`; each job rotates logs past 10 MB (`LOG_MAX_MB`) to `<log>.1` |
| List VMs | `/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli list` |

`provider/status.sh` reports the Mac's health in about a second and only reads. It checks every provider's agent, netproxy's agent and socket, CPU and memory use across running VMs against `MAX_ORB_CPUS` and `MAX_ORB_MEMORY_GB`, free disk against `MIN_FREE_DISK_GB`, running and suspended orbs, project snapshots, and recent warnings or errors in each log. Passing `--check-upstream` also runs `golden/fetch-upstream.py --check`, reporting whether Amp changed its orb runtime since the golden was fetched. Any line marked `PROBLEM` needs attention, and the script exits `1`. Pass any custom `MAX_ORB_CPUS` / `MAX_ORB_MEMORY_GB` values in the environment if you changed them in `provider/run.sh`.

Run only one `amp orb provider` per token: two processes on the same token each start their own orbs. Each provider updates `amp` and restarts itself. Restarting netproxy interrupts orb connections for a few seconds; orbs cloned from `orb-golden-20261210b` or newer reconnect on their own ([network.md](network.md#operate)).

Never print or commit a provider token (`~/.config/vmpal-orbs/provider-token` or `~/.config/vmpal-orbs/providers/*.token`).

## Several providers on one Mac

One Mac can serve several Amp orb providers at once, such as a personal provider and one or more workspace providers: one `amp orb provider` process per token, each with its own launchd agent, log, and snapshot pool (`provider/providers.sh`).

| Provider | Token (mode 600) | launchd agent | Log | Project snapshots |
|---|---|---|---|---|
| `<name>` (recommended) | `~/.config/vmpal-orbs/providers/<name>.token` | `com.amcclosky.vmpal-orbs.provider.<name>` | `provider.<name>.log` | `orb-snap.<name>-<id>` |
| `vmpal-mini` (legacy default) | `~/.config/vmpal-orbs/provider-token` | `com.amcclosky.vmpal-orbs.provider` | `provider.log` | `orb-snap-<id>` |

Each provider keeps its own pool of project snapshots (default `KEEP_SNAPSHOTS=25` most recently used), so one account's snapshots never evict or serve another's. Plan disk space accordingly: a snapshot takes about 5 GB, so a full pool of 25 takes roughly 125 GB. Orbs are named after their thread (`amp-<thread id>`), so two providers' orbs never share a name, lock, or lineage file.

All providers on the Mac share `dispatch.sh`, the golden VM, the CPU and memory limits (every running VM counts, whichever provider started it), the disk guard, and `vmpal-netproxy`.

To add a provider named `<name>`:

1. Create the provider in Amp as the account it serves: **Add Provider** in personal **Settings → Orbs**, or **Add Orb Provider** in a workspace's **Settings → Orbs** (requires a workspace admin). Save the `aop_live_…` token, shown once, in `~/.config/vmpal-orbs/providers/<name>.token` with mode `600`.
2. Run `launchd/install.sh provider:<name>` to start its agent without disturbing the others.
3. Add the orb types (`small`, `medium`, `large`) and enable **Idle Orb Cleanup** in its **Edit** dialog on ampcode.com.

To remove one: run `launchctl bootout gui/$(id -u)/com.amcclosky.vmpal-orbs.provider.<name>`, then delete its plist in `~/Library/LaunchAgents/` and its token file.

## Known gaps

- **Single Mac, no failover.** Project snapshots live only on the host Mac.
- **Nothing runs after a reboot until someone logs in.** Netproxy and the providers are user LaunchAgents (`RunAtLoad`, `KeepAlive`). With FileVault enabled, macOS waits at the unlock screen after a restart and cannot auto-login; logging in starts them again.
- **A snapshot pause loses that orb's memory.** VMPal clones only a shut-down VM. Only the pause that saves a project snapshot pays this; Amp then runs `.agents/resume` on the next wake.
- **Debian 13 vs Debian 12.** The golden VM is Debian 13 with Amp's own pieces from Amp's Debian 12 arm64 orb image. Amp's smoke test passes; `golden/fetch-upstream.py --check` flags when Amp's image changes.
- **MemoryHigh override.** Amp-hosted orbs set no `MemoryHigh`, while Amp's bootstrap gives self-hosted ones a soft limit below `MemoryMax`. The golden overrides it to `infinity`, so a runaway command is OOM-killed instead of throttled forever.
- **No IPv6 and no ping** from orbs (`vmpal-netproxy` forwards IPv4 TCP and UDP only).
- **Testing orb threads.** Don't test with `amp threads continue -x`: it runs on the local executor rather than in the orb. Wake orb threads from the web app or with a message.
