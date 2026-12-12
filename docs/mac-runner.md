# A macOS VM as an Amp runner (`runner/`)

`runner/mac-runner.sh` makes a macOS VM in [VMPal](https://vmpal.app) that runs an Amp [runner](https://ampcode.com/docs/cli/runners)
(`amp --no-tui`), so threads can do macOS and iOS work on an Apple Silicon Mac: pick the runner's name (default `vmpal-mac-runner`) in a new
thread's location picker on ampcode.com, or pass `executor: runner` with that runner ID. It is not an
orb type and not part of the orb provider: Amp doesn't start, pause, or delete the VM, and every
thread on it shares the one machine. Amp's orb runtime is Linux-only, so macOS orbs aren't supported.

```sh
runner/build-golden.sh <golden>        # build the macOS golden the runners are cloned from
runner/mac-runner.sh create [<name>]   # clone the golden, set it up, sign in, start the runner
runner/mac-runner.sh setup  [<name>]   # rewrite the runner's LaunchAgent from runner/guest, restart it
runner/mac-runner.sh login  [<name>]   # sign in again (a device link), restart the runner
runner/mac-runner.sh tools  [<name>]   # apply runner/guest/mise.toml: tools, Homebrew, settings
runner/mac-runner.sh xcode  [<name>]   # install the host Mac's Xcode and an iOS Simulator runtime
runner/mac-runner.sh start  [<name>]   # boot the VM; the runner starts with it
runner/mac-runner.sh stop   [<name>]   # shut it down; the runner goes offline
runner/mac-runner.sh status [<name>]   # VM state, `amp runner list` and the runner's log
runner/mac-runner.sh delete [<name>]   # delete the VM, and its Amp sign-in with it
```

`<name>` is both the VM's name and the runner's ID (default `vmpal-mac-runner`).

## What's in a runner

| Piece | Where it comes from |
|---|---|
| macOS (newest virtual-Mac restore image), the account VMPal made (signs in at boot), passwordless sudo, VMPal Tools | `build-golden.sh` |
| Command Line Tools, tmux, Node (LTS), ripgrep, gh, jq, uv (mise shims), Homebrew | `runner/guest/mise.toml`, applied by `tools` |
| No automatic macOS or App Store downloads and installs, no sleep, no screen saver | the same `mise.toml` |
| `serve-sim`, for `amp orb simulator serve` | the same `mise.toml`, checked hourly |
| Xcode and its paired iOS Simulator runtime | `xcode`, copied from the host Mac |
| The Amp CLI; the runner's LaunchAgent and the VM's name | `build-golden.sh`; `create` |

## What `create` does

1. Clones the golden (`MAC_RUNNER_GOLDEN`, default `mac-runner-golden-20261212`). A clone is
   instant and shares the golden's disk; it has a 128 GB limit.
2. Sizes it at 4 CPUs and 8 GB (`MAC_RUNNER_CPUS`, `MAC_RUNNER_MEMORY_GB`) and starts it only if
   all running VMs together stay within the host Mac's capacity limits (`MAX_ORB_CPUS` default 12,
   `MAX_ORB_MEMORY_GB` default 24), so live orbs keep room.
3. Runs `runner/guest/setup-runner.sh` in the VM: names the VM after the runner, makes `~/code`,
   and writes the LaunchAgent `com.vmpal-orbs.amp-runner`, which runs `amp --no-tui --runner-id
   <name> --discover-dirs --remote-control-portals --desktop --remote-control-terminal --amp-env
   --share` in `~/code` and restarts it if it exits (see [Thread tabs, Secrets and sharing](#thread-tabs-secrets-and-sharing)). It is a launchd job because
   `vmpal exec` ends the processes it starts.
4. Signs in ([below](#signing-in)), loads the LaunchAgent, and waits until `amp runner list` in the VM shows it.

Threads start in `~/code` or any Git checkout up to two levels beneath it. Clone a repository there
(from a thread, or `vmpal exec`) and it shows up in the picker. The runner updates itself.

## Thread tabs, Secrets and sharing

The runner's flags ([Amp's runner docs](https://ampcode.com/docs/cli/runners)) give its threads:

- **Portal** (`--remote-control-portals`): `amp orb service start <name> --command '...' --portal`
  serves a dev server in the thread's Portal tab. For the iOS Simulator:
  `amp orb service start simulator --command 'amp orb simulator serve' --portal`, with an iPhone
  booted (`xcrun simctl boot <udid>`).
- **Desktop** (`--desktop`): the VM's display, seen and controlled from the thread. It needs the
  macOS permissions below.
- **Terminal** (`--remote-control-terminal`): a shell in tmux, which `mise.toml` installs.
- **Secrets & Env Vars** (`--amp-env`): the variables set on ampcode.com reach the thread's
  commands, without restarting the runner. Shared, the runner gets only the workspace's and the
  project's, not personal ones, for every thread including your own.
- **Sharing** (`--share`): the runner is shared with the workspace of the account it is signed in
  to (`amp account list` in the VM shows the account).
  Members see it under Shared Runners, and their threads run as the VM's account, with its
  sign-ins. To run a personal-only runner, remove `--share` from `runner/guest/com.vmpal-orbs.amp-runner.plist`
  and run `runner/mac-runner.sh setup [<name>]`.

`setup` rewrites the LaunchAgent from `runner/guest` and restarts the runner with the new flags,
keeping its sign-in. Restarting it cuts off threads mid-turn: check none is running first.

### Desktop: Screen Recording and Accessibility, from the golden

The Desktop tab needs Screen Recording and Accessibility for **Amp Desktop Helper**, and threads'
own `screencapture` and `osascript` need them for **amp**. `build-golden.sh` grants all four in the
golden by clicking System Settings through VMPal, and clones start with them: macOS keeps them in
the disk's TCC database. With System Integrity Protection on, nothing can write that database
directly, and no profile can grant Screen Recording, so the script clicks. CI images (Tart,
GitHub's runner images, Anka) turn SIP off and write the rows instead; the golden keeps SIP on.

A grant matches the app's bundle ID (the helper) or path (`~/.amp/bin/amp`) and its signature's
identifier and Amp's team ID, not the helper's versioned folder, so it holds when `amp` updates
itself. Tested on a fresh clone: `amp runner desktop status` said Allowed for both, and a copy of
the helper in another version's folder reported both granted too.

`amp runner desktop status` in a VM shows the helper's. To grant them by hand in a VM made from an
older golden, on its screen (`vmpal show <name>`; VMPal signs in at the lock screen):

1. System Settings › Privacy & Security › Screen & System Audio Recording: turn on **Amp Desktop
   Helper**, then click **Quit & Reopen**. Click **+**, press ⌘⇧G, type `~/.amp/bin/`, press
   Return, type `amp`, press Return, and check **amp** is on.
2. Privacy & Security › Device Control and Data Access (Accessibility before macOS 27): the same
   two, typing the account's password when asked.

## Signing in

The runner signs in with Amp's device login. `create` and `login` run `amp login` in the VM and
print a link and a code: open the link in a browser signed in to Amp, check the code, confirm. The
code expires after about 15 minutes; run `login` again for a new one. The Amp CLI can't mint an
access token, and this way no credential ever touches the host Mac, the repo, or a thread: it stays in
the VM account's mode-600 `~/.local/share/amp`. Deleting the VM deletes it.

## After the Mac restarts

The runner comes back when its VM starts, and nothing starts the VM after the Mac restarts. Do one of:

- **Start it by hand** after a restart: `runner/mac-runner.sh start [<name>]`. It checks the `MAX_ORB_CPUS` / `MAX_ORB_MEMORY_GB`
  limit first, so live orbs keep their room.
- **Have VMPal start it at login**: `vmpal set <name> --start-at-login on` (or the VM's
  settings in VMPal). VMPal starts it in the background when you log in to the Mac, without the
  capacity check: orbs that resume afterwards find 4 CPUs and 8 GB taken. VMPal runs in your
  session, so this only starts the VM unattended if the Mac logs in by itself (System Settings >
  Users & Groups > Automatically log in as), and macOS allows that only with FileVault off. With
  FileVault on and no automatic login, the Mac waits for someone to log in after a restart,
  as the orb providers and netproxy do. `--start-at-login off` undoes it.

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
- `pmset`: no sleep, and no screen saver, which would lock the screen the Desktop tab shows.
- Checks it can't fix: FileVault is off and the account logs in at boot, which the runner needs.
- The `bootstrap` task installs Homebrew in `/opt/homebrew`, for threads that run `brew install`.
- The `serve-sim` task installs [serve-sim](https://github.com/EvanBacon/serve-sim), which
  `amp orb simulator serve` runs, in `~/.amp/serve-sim/<version>`, with the version that the
  installed `amp` names. The runner updates `amp` by itself and a new one may pin a newer
  serve-sim, so the LaunchAgent `dev.mise.serve-sim` runs the task every hour
  (`~/Library/Logs/serve-sim.log`).

To add a tool for every runner, add it to `mise.toml`, run `tools` on the running runner, and on
the golden when you next update it.

## Xcode and the iOS Simulator

`xcode` installs Xcode and an iOS Simulator runtime in a VM, taking both from the host Mac, so no Apple
ID is needed: it packs `/Applications/Xcode.app` (`XCODE_APP`) with `ditto`, downloads the iOS
runtime that Xcode pairs with (`xcodebuild -downloadPlatform iOS -exportPath`, cached in
`~/Library/Caches/vmpal-orbs/xcode/<Xcode build>/`, about 8 GB; it installs on the host Mac too),
copies both in, and runs `runner/guest/install-xcode.sh` there: it selects the Xcode, accepts its
licence, runs `-runFirstLaunch`, and imports the runtime. Running it again skips what's there.

Make a test app with a Simulator in a thread on the runner: `xcrun simctl list devices available`
lists the iPhones; `xcodebuild -scheme <app> -destination 'platform=iOS Simulator,name=iPhone 17'
build`, then `xcrun simctl boot`, `install`, and `launch`.

## The golden

`runner/build-golden.sh <name>` builds it from scratch in about 20 minutes, mostly copying Xcode:

1. Fetches the newest restore image for virtual Macs from Apple's catalog into
   `~/Library/Caches/vmpal-orbs/ipsw/` (about 25 GB; `IPSW=<path>` uses one you have). VMPal's own
   `create download:macOS` failed with "The restore image catalog failed to load".
2. `vmpal create` from it, 4 CPUs, 8 GB, a 128 GB disk limit, VMPal's shared network, no
   clipboard, drag and drop, or shared Downloads.
3. VMPal Tools, so `vmpal exec` works: the script restarts the VM once, which was enough on
   VMPal 0.132. If commands still can't run, it prints what to do on the VM's screen and waits
   30 minutes: open Terminal, run the VMPal Tools installer from `/Volumes/My Shared Files`, turn on
   Accessibility for VMPal Tools in System Settings, and click Allow if macOS asks whether VMPal
   Tools may administer the computer. An agent does that with `vmpal ui <name> status`, `observe`,
   `click --text` and `type --file` (or the VMPal MCP's `vmpal_act`), then runs the script again.
4. Passwordless sudo, with the password VMPal keeps (passed in an environment variable).
5. The Amp CLI, then `tools` and `xcode` as above.
6. The Desktop grants above. It turns on VMPal Tools in Accessibility first, so VMPal reads the
   screen as a tree, then switches on or adds (with +) each app, and types the account's password
   when macOS asks. If that fails it prints what to click and waits.
7. Removes any Amp sign-in and shell history, and shuts down. A golden stays shut down: VMPal
   clones only a shut-down VM.

Every step is skipped when done, so run it again after anything stops it. Point
`MAC_RUNNER_GOLDEN` (or the default in `mac-runner.sh`) at a new golden once a runner made from it
works. To update the golden in place instead, start it, run `mac-runner.sh tools <golden>` or
`xcode <golden>`, then `mac-runner.sh stop <golden>`. Runners already made keep what they have;
update a running one the same way, with no new sign-in.

## Network: VMPal's shared NAT

The runner VM is on VMPal's shared network, and **its threads reach the internet, the host Mac
(192.168.64.1: SSH, Screen Sharing, DNS), the LAN, and Tailscale**, tested from a macOS guest.
Linux orbs are kept off all of that by `vmpal-netproxy` ([network.md](network.md)); the runner isn't, by
choice for now. VMPal has no internet-only mode for full macOS VMs (only Agent OS VMs and Linux
sandboxes have one), and `vmpal run --isolated` still uses the shared NAT.

Two stricter options are in the repo, unused:

- **netproxy with macfwd** (`netproxy/cmd/macfwd`, `runner/macfwd/`): the orbs' isolation for a
  macOS guest, through a fake Ethernet pair and a second netproxy on its own socket. Tested:
  ampcode.com answered, the host Mac was refused. It would replace `--network on` with the orbs'
  `--network off --vsock-forward 1024:<socket>:to-mac`.
- **A pf firewall** (`runner/pf/`): a root daemon that keeps rules in anchor
  `com.apple/vmpal-mac-runner` on VMPal's shared bridge, refusing the host Mac, private ranges,
  Tailscale, and IPv6. It covers every VM on the shared network. The rules parse; it was never
  installed (`sudo runner/pf/install.sh`).

## Limits

- **Two macOS VMs at once.** macOS allows two running macOS VMs per Mac; the runner takes one, and
  a golden build or update takes the other.
- **Not an orb.** No VM per thread, no snapshots, no pause when idle: stop it with `stop` to give
  its CPUs and memory back. Threads on it can overwrite each other in the same directory; use
  worktrees.
- **The guest sees a large virtual disk**, capped at 128 GB by VMPal (Xcode and the iOS runtime take
  about 25 GB of it). Watch free space with `vmpal info <name>` before big builds.
- **Apple's licence.** Apple's macOS licence allows macOS VMs for development and testing. The
  default LaunchAgent enables workspace sharing (`--share`), and whether sharing a macOS VM across
  a workspace fits Apple's licence isn't settled. Remove `--share` if you want a personal-only runner.
