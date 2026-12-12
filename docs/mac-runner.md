# A macOS VM as an Amp runner

`runner/mac-runner.sh` makes a macOS VM in VMPal that runs an Amp [runner](https://ampcode.com/docs/cli/runners)
(`amp --no-tui`), so threads can do macOS and iOS work on this Mac: pick `vmpal-mac-runner` in a new
thread's location picker on ampcode.com, or pass `executor: runner` with that runner ID. It is not an
orb type and not part of the orb provider: Amp doesn't start, pause or delete the VM, and every
thread on it shares the one machine. Amp's orb runtime is Linux-only, so macOS orbs aren't supported.

```sh
runner/build-golden.sh <golden>        # build the macOS golden the runners are cloned from
runner/mac-runner.sh create [<name>]   # clone the golden, set it up, sign in, start the runner
runner/mac-runner.sh login  [<name>]   # sign in again (a device link), restart the runner
runner/mac-runner.sh tools  [<name>]   # apply runner/guest/mise.toml: tools, Homebrew, settings
runner/mac-runner.sh xcode  [<name>]   # install this Mac's Xcode and an iOS Simulator runtime
runner/mac-runner.sh start  [<name>]   # boot the VM; the runner starts with it
runner/mac-runner.sh stop   [<name>]   # shut it down; the runner goes offline
runner/mac-runner.sh status [<name>]   # VM state, `amp runner list` and the runner's log
runner/mac-runner.sh delete [<name>]   # delete the VM, and its Amp sign-in with it
```

`<name>` is both the VM's name and the runner's ID (default `vmpal-mac-runner`).

## What's in a runner

| Piece | Where it comes from |
|---|---|
| macOS 27.2.1, the account VMPal made (signs in at boot), passwordless sudo, VMPal Tools | `build-golden.sh` |
| Command Line Tools, tmux, Node (LTS), ripgrep, gh, jq, uv (mise shims), Homebrew | `runner/guest/mise.toml`, applied by `tools` |
| No automatic macOS or App Store downloads and installs, no sleep | the same `mise.toml` |
| Xcode 27.2 and the iOS 27.2 Simulator runtime | `xcode`, from this Mac |
| The Amp CLI; the runner's LaunchAgent and the VM's name | `build-golden.sh`; `create` |

## What `create` does

1. Clones the golden (`MAC_RUNNER_GOLDEN`, default `mac-runner-golden-20261212`). A clone is
   instant and shares the golden's disk; it has a 128 GB limit.
2. Sizes it at 4 CPUs and 8 GB (`MAC_RUNNER_CPUS`, `MAC_RUNNER_MEMORY_GB`) and starts it only if
   all running VMs together stay within the provider's 12 CPUs and 24 GB (`MAX_ORB_CPUS`,
   `MAX_ORB_MEMORY_GB`), so live orbs keep room.
3. Runs `runner/guest/setup-runner.sh` in the VM: names the VM after the runner, makes `~/code`,
   and writes the LaunchAgent `com.vmpal-orbs.amp-runner`, which runs `amp --no-tui --runner-id
   <name> --discover-dirs` in `~/code` and restarts it if it exits. It is a launchd job because
   `vmpal exec` ends the processes it starts.
4. Signs in (below), loads the LaunchAgent and waits until `amp runner list` in the VM shows it.

Threads start in `~/code` or any Git checkout up to two levels beneath it. Clone a repository there
(from a thread, or `vmpal exec`) and it shows up in the picker. The runner updates itself.

## Signing in

The runner signs in with Amp's device login. `create` and `login` run `amp login` in the VM and
print a link and a code: open the link in a browser signed in to Amp, check the code, confirm. The
code expires after about 15 minutes; run `login` again for a new one. The Amp CLI can't mint an
access token, and this way no credential ever touches this Mac, the repo or a thread: it stays in
the VM account's mode-600 `~/.local/share/amp`. Deleting the VM deletes it.

## After this Mac restarts

The runner comes back when its VM starts, and nothing starts the VM after this Mac restarts. Do one of:

- **Start it by hand** after a restart: `runner/mac-runner.sh start`. It checks the 12 CPU / 24 GB
  limit first, so live orbs keep their room.
- **Have VMPal start it at login**: `vmpal set vmpal-mac-runner --start-at-login on` (or the VM's
  settings in VMPal). VMPal starts it in the background when you log in to this Mac, without the
  capacity check: orbs that resume afterwards find 4 CPUs and 8 GB taken. VMPal runs in your
  session, so this only starts the VM unattended if this Mac logs in by itself (System Settings >
  Users & Groups > Automatically log in as), and macOS allows that only with FileVault off. This
  Mac has FileVault on and no automatic login, so it waits for someone to log in after a restart,
  as the providers and netproxy do. `--start-at-login off` undoes it.

Inside the VM nothing else is needed: the account signs in at boot and launchd starts the runner,
with the sign-in it already has.

## Tools and settings: mise bootstrap

`tools` installs [mise](https://mise.jdx.dev) in the VM, copies `runner/guest/mise.toml` to
`~/.config/mise/config.toml`, and runs [`mise bootstrap`](https://mise.jdx.dev/bootstrap.html),
which applies only what differs, so it is safe to run again (a second run takes under a second):

- `[bootstrap.macos] command_line_tools`: Command Line Tools, through `softwareupdate`.
- `[tools]`: tmux (the Terminal tab needs it), Node, ripgrep, gh, jq and uv, as mise shims in
  `~/.local/share/mise/shims`, which login shells and the runner's LaunchAgent have on `PATH`.
- System preferences in `/Library/Preferences`: macOS and the App Store don't download or install
  updates by themselves, so nothing changes or restarts under a running thread. macOS 27 still
  checks for updates (`softwareupdate --schedule` says on); it ignores the setting that turns
  checking off.
- `pmset`: no sleep.
- Checks it can't fix: FileVault is off and the account logs in at boot, which the runner needs.
- The `bootstrap` task installs Homebrew in `/opt/homebrew`, for threads that run `brew install`.

To add a tool for every runner, add it to `mise.toml`, run `tools` on the running runner, and on
the golden when you next update it.

## Xcode and the iOS Simulator

`xcode` installs Xcode and an iOS Simulator runtime in a VM, taking both from this Mac, so no Apple
ID is needed: it packs `/Applications/Xcode.app` (`XCODE_APP`) with `ditto`, downloads the iOS
runtime that Xcode pairs with (`xcodebuild -downloadPlatform iOS -exportPath`, cached in
`~/Library/Caches/vmpal-orbs/xcode/<Xcode build>/`, about 8 GB; it installs on this Mac too),
copies both in, and runs `runner/guest/install-xcode.sh` there: it selects the Xcode, accepts its
licence, runs `-runFirstLaunch` and imports the runtime. Running it again skips what's there.

Make a test app with a Simulator in a thread on the runner: `xcrun simctl list devices available`
lists the iPhones; `xcodebuild -scheme <app> -destination 'platform=iOS Simulator,name=iPhone 17'
build`, then `xcrun simctl boot`, `install` and `launch`.

## The golden

`runner/build-golden.sh <name>` builds it from scratch in about 20 minutes, mostly copying Xcode:

1. Fetches the newest restore image for virtual Macs from Apple's catalog into
   `~/Library/Caches/vmpal-orbs/ipsw/` (about 25 GB; `IPSW=<path>` uses one you have). VMPal's own
   `create download:macOS` failed with "The restore image catalog failed to load".
2. `vmpal create` from it, 4 CPUs, 8 GB, a 128 GB disk limit, VMPal's shared network, no
   clipboard, drag and drop or shared Downloads.
3. VMPal Tools, so `vmpal exec` works: the script restarts the VM once, which was enough on
   VMPal 0.132. If commands still can't run, it prints what to do on the VM's screen and waits
   30 minutes: open Terminal, run the VMPal Tools installer from `/Volumes/My Shared Files`, turn on
   Accessibility for VMPal Tools in System Settings, and click Allow if macOS asks whether VMPal
   Tools may administer the computer. An agent does that with `vmpal ui <name> status`, `observe`,
   `click --text` and `type --file` (or the VMPal MCP's `vmpal_act`), then runs the script again.
4. Passwordless sudo, with the password VMPal keeps (passed in an environment variable).
5. The Amp CLI, then `tools` and `xcode` as above.
6. Removes any Amp sign-in and shell history, and shuts down. A golden stays shut down: VMPal
   clones only a shut-down VM.

Every step is skipped when done, so run it again after anything stops it. Point
`MAC_RUNNER_GOLDEN` (or the default in `mac-runner.sh`) at a new golden once a runner made from it
works. To update the golden in place instead, start it, run `mac-runner.sh tools <golden>` or
`xcode <golden>`, then `mac-runner.sh stop <golden>`. Runners already made keep what they have;
update a running one the same way, with no new sign-in.

## Network: VMPal's shared NAT

The runner VM is on VMPal's shared network, and **its threads reach the internet, this Mac
(192.168.64.1: SSH, Screen Sharing, DNS), the LAN and Tailscale**, tested from a macOS guest.
Orbs are kept off all of that by vmpal-netproxy ([network.md](network.md)); the runner isn't, by
choice for now. VMPal has no internet-only mode for full macOS VMs (only Agent OS VMs and Linux
sandboxes have one), and `vmpal run --isolated` still uses the shared NAT.

Two stricter options are in the repo, unused:

- **netproxy with macfwd** (`netproxy/cmd/macfwd`, `runner/macfwd/`): the orbs' isolation for a
  macOS guest, through a fake Ethernet pair and a second netproxy on its own socket. Tested:
  ampcode.com answered, this Mac was refused. It would replace `--network on` with the orbs'
  `--network off --vsock-forward 1024:<socket>:to-mac`.
- **A pf firewall** (`runner/pf/`): a root daemon that keeps rules in anchor
  `com.apple/vmpal-mac-runner` on VMPal's shared bridge, refusing this Mac, private ranges,
  Tailscale and IPv6. It covers every VM on the shared network. The rules parse; it was never
  installed (`sudo runner/pf/install.sh`).

## Limits

- **Two macOS VMs at once.** macOS allows two running macOS VMs per Mac; the runner takes one, and
  a golden build or update takes the other.
- **Not an orb.** No VM per thread, no snapshots, no pause when idle: stop it with `stop` to give
  its CPUs and memory back. Threads on it can overwrite each other in the same directory; use
  worktrees.
- **The guest sees a 926 GiB disk**, capped at 128 GB by VMPal (Xcode and the iOS runtime take
  about 25 GB of it). Watch free space with `vmpal info <name>` before big builds.
- Apple's licence allows macOS VMs for development and testing, which one person's threads are.
  Don't share the runner with a workspace (`--share`) without checking that.
