# macOS runner for Xcode and iOS Simulator

An [Amp runner](https://ampcode.com/docs/cli/runners) gives threads a persistent macOS VM. Threads share its files, desktop and signed-in account. Amp does not create, pause or delete this VM for each thread.

## Limits

**Workspace sharing is enabled by default.** The [guest LaunchAgent](../runner/guest/com.morbs.amp-runner.plist) includes `--share`. Workspace members can run commands as the VM account, which has passwordless sudo and access to its sign-ins. Shared runners receive workspace and project environment variables and secrets, excluding personal ones, even for your own threads.

**Apple's licence question remains open.** Apple's macOS licence allows virtual machines for development and testing. Whether sharing a macOS VM across a workspace fits that licence is unsettled. For a personal runner, remove the `<string>--share</string>` line before `create` or `setup`.

VMPal's shared NAT lets threads reach the host Mac, LAN and Tailscale. The [Linux orb proxy](network.md) does not protect this VM. The optional `runner/macfwd/` and `runner/pf/` configurations are outside the setup scripts. The latter affects every VM on the shared bridge.

## Build and sign in

Use an Apple Silicon Mac with [VMPal](https://vmpal.com/download) and `/Applications/Xcode.app` installed. Set `XCODE_APP` for another location. Allow about 150 GB free, including caches for the macOS restore image (about 25 GB) and Simulator runtime (about 8 GB). macOS allows two running macOS VMs per Mac. A build uses one slot, 4 CPUs and 8 GB of memory.

1. Choose a unique golden name. From the repository root, run:

   ```sh
   golden=mac-runner-golden-$(date +%Y%m%d-%H%M)
   runner/build-golden.sh "$golden"
   ```

2. Follow the prompts on the VM screen to install VMPal Tools and approve [Desktop permissions](#desktop-permissions). The [builder](../runner/build-golden.sh) waits up to 30 minutes for manual steps. Rerun with the same name to resume. It installs Amp, Homebrew, mise tools, Xcode and an iOS runtime, removes Amp sign-in data and shuts down. Keep the golden stopped.
3. Confirm the sharing setting. Replace `<name>` with an unused hostname of up to 63 letters, digits or hyphens. This is both the VM name and runner ID.

   ```sh
   name='<name>'
   MAC_RUNNER_GOLDEN="$golden" runner/mac-runner.sh create "$name"
   runner/mac-runner.sh status "$name"
   ```

4. During `create`, open the device login link, check the code and approve the intended Amp account. If it expires, run `runner/mac-runner.sh login "$name"` for a new code. The sign-in stays in the clone.
5. Select the runner in a new thread. Run `xcodebuild -version`, `xcrun simctl list runtimes` and `amp runner desktop status` inside the VM. Check that an iOS runtime is available and both Desktop permissions say `Allowed`.

## Desktop permissions

In the VM, open **System Settings → Privacy & Security**. Enable **Amp Desktop Helper** and **amp** under both **Screen & System Audio Recording** and **Device Control and Data Access** (also called **Accessibility**). If `amp` is missing, use **+** and press ⌘⇧G to select `~/.amp/bin/amp`. Approve **Quit & Reopen** if prompted.

For a Simulator portal, boot an available device with `xcrun simctl boot <udid>` and run `amp orb service start simulator --command 'amp orb simulator serve' --portal` in the runner thread. The [mise configuration](../runner/guest/mise.toml) installs tmux for Terminal and checks Amp's required `serve-sim` version hourly.

## Manage the VM

Run `runner/mac-runner.sh <command> <name>` on the host. Use separate Git worktrees under `~/code` for concurrent threads. The guest can report more space than its 128 GB VMPal cap, so check disk usage in VMPal before large builds.

| Command | When to use it |
| --- | --- |
| `status` | Check the VM, runner list and recent `~/Library/Logs/amp-runner.log` entries. Keep account details private. |
| `setup` | Apply guest plist changes and restart the runner between turns. This interrupts active work. |
| `tools` | Reapply mise tools and system settings to the specified VM. |
| `xcode` | Copy a different host Xcode build and install an iOS runtime if none is present. Allow 30 GB under the VM cap. The download can install the runtime on the host too. |
| `stop` / `start` | Release or reclaim resources. The VM does not pause when idle. |
| `delete` | Permanently remove the VM, its files and its Amp sign-in. |

`MAC_RUNNER_CPUS` and `MAC_RUNNER_MEMORY_GB` default to 4 and 8. Use the same overrides for creation and subsequent starts so the capacity check matches the VM. Set `MAX_ORB_CPUS` and `MAX_ORB_MEMORY_GB` to match the [host limits](mac-provider.md#set-capacity). Updating a golden does not update its clones.

## After the Mac restarts

Log in to the host and run `runner/mac-runner.sh start "$name"`. The guest signs in automatically and launchd starts the runner. VMPal's **Start at Login** option skips the script's capacity check. With FileVault on, the host still requires manual unlock.
