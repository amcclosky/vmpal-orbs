# Linux orbs on a Mac

Each Amp thread gets an arm64 Debian 13 VM. Personal and workspace providers can share one Mac, [network proxy](network.md) and [golden VM](golden.md), the template for new orbs. Each provider has its own LaunchAgent, token, log and project snapshots.

## Prepare the Mac

Already hosting orbs? Run `provider/status.sh` and [add a provider](#add-a-provider) without rebuilding the host.

Use an Apple Silicon Mac with [VMPal](https://vmpal.com/download) in `/Applications`, Python 3, Go and the [Amp CLI](https://ampcode.com/docs/cli). Make sure `amp` is in the [LaunchAgent's search path](../provider/run.sh). Keep the checkout in a stable location: launchd uses its absolute path.

From the repository root, choose an unused VM name and run:

```sh
golden=orb-golden-$(date +%Y%m%d)
netproxy/build.sh
launchd/install.sh netproxy
golden/build.sh "$golden" --create
DEFAULT_GOLDEN="$golden" provider/verify-lifecycle.sh
```

The lifecycle suite creates and deletes test VMs. It checks cloning, suspend and resume, network recovery, snapshot separation and failed jobs. Once it passes, set the fallback value of `DEFAULT_GOLDEN` in [provider/run.sh](../provider/run.sh) to the exact VM name. Leave the VM shut down. For an existing provider, [test the candidate in a thread](golden.md#test-a-candidate) before switching.

## Set capacity

The [dispatcher](../provider/dispatch.sh) counts every running VMPal VM, including runners and builds. Defaults are 12 CPUs and 24 GB total. To change them, add `export MAX_ORB_CPUS=…` and `export MAX_ORB_MEMORY_GB=…` before `exec` in `provider/run.sh`. Leave room for macOS and pass the same limits to `provider/status.sh` and any runner commands. Suspended VMs use disk instead of RAM.

| [Orb type](../provider/orb-types) | CPUs | Memory |
| --- | ---: | ---: |
| `small` | 2 | 4 GB |
| `medium` (default) | 4 | 8 GB |
| `large` | 8 | 16 GB |

Each clone has a 64 GB disk limit. Budget up to its RAM size for a suspended session and roughly 5 GB per project snapshot. Each provider keeps its 25 most recently used snapshots by default. Export `KEEP_SNAPSHOTS` in `provider/run.sh` to adjust that count. Below `MIN_FREE_DISK_GB` (20 by default), new clones fail but existing orbs can start.

## Add a provider

1. Choose an unused local name such as `personal`. Use letters, digits, dots, underscores or hyphens. Start with a letter and avoid the reserved default name in [providers.sh](../provider/providers.sh).
2. In Amp, open **Settings → Orbs → Add Provider** or, as an admin, **Workspace Settings → Orbs → Add Orb Provider**. Keep the one-time token on screen.
3. In your own Mac terminal, set `name` below and run the commands. Paste the token only at the hidden prompt and press Return. The command refuses to overwrite an existing file.

```sh
name=personal
mkdir -p ~/.config/morbs/providers
chmod 700 ~/.config/morbs ~/.config/morbs/providers
bash -c 'umask 077; set -C; IFS= read -rs -p "Provider token: " token && test -n "$token" && printf "%s\n" "$token" > "$1"' _ "$HOME/.config/morbs/providers/$name.token"
```

Check that the file is nonempty and mode `600` without displaying it. Start just this agent:

```sh
launchd/install.sh "provider:$name"
provider/status.sh
```

In the provider's **Edit** dialog, add the sizes that fit, choose a default and enable **Idle Orb Cleanup**. Archiving a thread alone does not delete its disk. Select the provider in a new Amp thread and run `uname -m` (expect `aarch64`). In a morbs checkout, run `bash tools/orb-check.sh` inside the orb.

## Operations

Run only one `amp orb provider` per token. `provider/status.sh` checks agents, the socket, capacity, snapshots and logs. It reports `PROBLEM` and exits 1 when a check fails. Add `--check-upstream` to check the golden's inputs.

For a named provider, set `name` as above. Wait for jobs to finish before restarting:

```sh
agent="gui/$(id -u)/com.amcclosky.morbs.provider.$name"
launchctl print "$agent"
launchctl kickstart -k "$agent"
```

The installer reloads changed plists but leaves unchanged loaded agents alone. Logs live in `~/Library/Logs/morbs/` as `provider.<name>.log` and `netproxy.log`. Jobs rotate them at 10 MB by default. To retire an agent, run `launchctl bootout "$agent"`, then remove its plist from `~/Library/LaunchAgents/` and its token file.

## Recovery and limits

- New orbs clone the matching project snapshot or the golden. `~/.config/morbs/goldens` can map an image reference to a VM name, one space-separated pair per line. The dispatcher discards snapshots whose golden name or disk timestamp no longer matches, so Amp reruns `.agents/setup`.
- A normal pause saves memory and disk. A project snapshot requires sealing and shutting down the VM, so processes stop. Failed suspension, insufficient disk for memory or a damaged session also lead to a disk boot. Put service startup in `.agents/resume`.
- Jobs lock each orb for retries. A capacity failure returns exit 3. A failed new spawn removes its clone. If a resumed VM lacks networking, the dispatcher restarts `gvforwarder`. Check the thread's setup log for the failing step.
- There is no failover. Orbs and snapshots stay on this Mac. After a reboot, the user must log in for launchd to start the agents. FileVault requires manual unlock.
