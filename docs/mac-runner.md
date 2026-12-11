# A macOS VM as an Amp runner

`runner/mac-runner.sh` makes a macOS VM in VMPal that runs an Amp [runner](https://ampcode.com/docs/cli/runners)
(`amp --no-tui`), so threads can do macOS work on this Mac: pick `vmpal-mac-runner` in a new thread's
location picker on ampcode.com, or pass `executor: runner` with that runner ID. It is not an orb type
and not part of the orb provider: Amp doesn't start, pause or delete the VM, and every thread on it
shares the one machine. Amp's orb runtime is Linux-only, so macOS orbs aren't supported.

```sh
runner/mac-runner.sh create [<name>]   # clone the macOS golden, set it up, sign in, start the runner
runner/mac-runner.sh login  [<name>]   # sign in again (a device link), restart the runner
runner/mac-runner.sh start  [<name>]   # boot the VM; the runner starts with it
runner/mac-runner.sh stop   [<name>]   # shut it down; the runner goes offline
runner/mac-runner.sh status [<name>]   # VM state, `amp runner list` and the runner's log
runner/mac-runner.sh delete [<name>]   # delete the VM, and its Amp sign-in with it
```

`<name>` is both the VM's name and the runner's ID (default `vmpal-mac-runner`).

## What `create` does

1. Clones `macos-orb-research-golden` (`MAC_RUNNER_GOLDEN`): macOS 27.2.1, Command Line Tools,
   the Amp CLI, passwordless sudo. A clone is instant and shares the golden's disk.
2. Sizes it at 4 CPUs and 8 GB (`MAC_RUNNER_CPUS`, `MAC_RUNNER_MEMORY_GB`) and starts it only if
   all running VMs together stay within the provider's 12 CPUs and 24 GB (`MAX_ORB_CPUS`,
   `MAX_ORB_MEMORY_GB`), so live orbs keep room.
3. Runs `runner/guest/setup-runner.sh` in the VM: removes the golden's macfwd daemon, names the
   VM after the runner, makes `~/code`, and writes the LaunchAgent
   `com.vmpal-orbs.amp-runner`, which runs `amp --no-tui --runner-id <name> --discover-dirs` in
   `~/code` and restarts it if it exits. It is a launchd job because `vmpal exec` ends the processes
   it starts. The account signs in at boot, so the runner starts with the VM.
4. Signs in (below), loads the LaunchAgent and waits until `amp runner list` in the VM shows it.

Threads start in `~/code` or any Git checkout up to two levels beneath it. Clone a repository there
(from a thread, or `vmpal exec`) and it shows up in the picker. The runner updates itself.

## Signing in

The runner signs in with Amp's device login. `create` and `login` run `amp login` in the VM and
print a link and a code: open the link in a browser signed in to Amp, check the code, confirm. The
code expires after about 15 minutes; run `login` again for a new one. The Amp CLI can't mint an
access token, and this way no credential ever touches this Mac, the repo or a thread: it stays in
the VM account's mode-600 `~/.local/share/amp`. Deleting the VM deletes it.

## Network: VMPal's shared NAT

The runner VM is on VMPal's shared network, and **its threads reach the internet, this Mac
(192.168.64.1: SSH, Screen Sharing, DNS), the LAN and Tailscale**, tested from a macOS guest.
Orbs are kept off all of that by vmpal-netproxy ([network.md](network.md)); the runner isn't, by
choice for now. VMPal has no internet-only mode for full macOS VMs (only Agent OS VMs and Linux
sandboxes have one), and `vmpal run --isolated` still uses the shared NAT.

Two stricter options are in the repo, unused:

- **netproxy with macfwd** (`netproxy/cmd/macfwd`, `runner/guest/macfwd-net.sh` and its plist):
  the orbs' isolation for a macOS guest, through a fake Ethernet pair and a second netproxy on its
  own socket. Tested: ampcode.com answered, this Mac was refused.
- **A pf firewall** (`runner/pf/`): a root daemon that keeps rules in anchor
  `com.apple/vmpal-mac-runner` on VMPal's shared bridge, refusing this Mac, private ranges,
  Tailscale and IPv6. It covers every VM on the shared network. The rules parse; it was never
  installed (`sudo runner/pf/install.sh`).

## Limits

- **Two macOS VMs at once.** macOS allows two running macOS VMs per Mac; the runner takes one.
- **Not an orb.** No VM per thread, no snapshots, no pause when idle: stop it with `stop` to give
  its CPUs and memory back. Threads on it can overwrite each other in the same directory; use
  worktrees.
- **One golden, built by hand** (see the macOS orb research): VMPal Tools needed two on-screen
  privacy prompts. No Xcode, Homebrew, Node or tmux yet; install them in the VM as needed.
- **The guest sees a 926 GiB disk**, capped at 64 GB by VMPal. Watch free space before big builds.
- Apple's licence allows macOS VMs for development and testing, which one person's threads are.
  Don't share the runner with a workspace (`--share`) without checking that.
