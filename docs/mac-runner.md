# Set up a macOS runner for Xcode and iOS Simulator

Run the setup commands on the host Mac at the repository root. Use the same shell so `golden` and `name` stay set. Run the final checks in an [Amp runner](https://ampcode.com/docs/cli/runners) thread.

## Limits

**The runner shares the VM with your workspace by default.** Every thread uses the same files, desktop, and guest account. That account has passwordless `sudo` and access to its saved sign-ins. A shared runner receives workspace and project secrets and environment variables. It excludes personal values even for your own threads.

VMPal's shared network lets the guest reach the host Mac, the LAN, and Tailscale. The runner does not use the [Linux orb proxy](network.md). Setup leaves `runner/macfwd/` and `runner/pf/` inactive. The `pf` rules would affect every VM on the shared bridge.

**Apple's licence question remains open.** Apple's macOS licence allows virtual machines for development and testing. Whether the licence permits workspace members to share a macOS VM remains unsettled.

For a personal runner, remove `<string>--share</string>` from the [guest LaunchAgent](../runner/guest/com.morbs.amp-runner.plist) before you run `create` or `setup`.

## Build the golden VM

1. Install [VMPal](https://vmpal.com/download) and Xcode on an Apple Silicon Mac. If Xcode is outside `/Applications/Xcode.app`, set `XCODE_APP` to its path.
2. Allow about 150 GB of free disk space. The macOS restore image uses about 25 GB and the iOS runtime uses about 8 GB.
3. Reserve 4 CPUs and 8 GB of RAM for the build. Leave one of the Mac's two macOS VM slots free for the builder.
4. Choose an unused name for the golden VM. Run the [builder](../runner/build-golden.sh):

	```sh
	golden=mac-runner-golden-$(date +%Y%m%d-%H%M)
	runner/build-golden.sh "$golden"
	```

5. When the builder asks for input, install VMPal Tools on the VM screen. If necessary, [grant Desktop permissions](#grant-desktop-permissions). If a step times out after 30 minutes, rerun the builder with the same name.
6. Wait for the builder to shut down the golden VM. Leave it off so VMPal can clone it.

## Create the runner and sign in

1. Check the [workspace sharing setting](#limits). Choose an unused hostname of up to 63 letters, digits, or hyphens. Use the hostname for both the VM name and runner ID.
2. If you need different [capacity limits](mac-provider.md#set-capacity), set `MAX_ORB_CPUS` and `MAX_ORB_MEMORY_GB`. To change the runner's default allocation of 4 CPUs and 8 GB, set `MAC_RUNNER_CPUS` and `MAC_RUNNER_MEMORY_GB`. Use the same values on subsequent starts.
3. Replace `<name>` with the hostname. Create the runner:

	```sh
	name='<name>'
	MAC_RUNNER_GOLDEN="$golden" runner/mac-runner.sh create "$name"
	```

4. Open the device login link in a browser. Check the code and the Amp account before you approve the sign-in. If the code expires, run `runner/mac-runner.sh login "$name"`.
5. Run `runner/mac-runner.sh status "$name"`. Check that the VM is running and the runner appears in the list. Keep account details in the log private.

## Check Xcode and Desktop

Select the runner in a new Amp thread. Run these commands in the VM:

```sh
xcodebuild -version
xcrun simctl list runtimes
amp runner desktop status
```

Check the Xcode version and look for an available iOS runtime. Both Desktop permissions should say `Allowed`.

To open a Simulator portal, run `xcrun simctl list devices available`. Replace `<udid>` with a device ID in `xcrun simctl boot <udid>`. After the device boots, run:

```sh
amp orb service start simulator --command 'amp orb simulator serve' --portal
```

## Grant Desktop permissions

If the builder or the Desktop check reports missing permissions, use the VM screen.

1. Open **System Settings** in the guest. Select **Privacy & Security**.
2. Under **Screen & System Audio Recording**, enable **Amp Desktop Helper** and **amp**.
3. If **amp** is missing, click **+**. Press ⌘⇧G and select `~/.amp/bin/amp`.
4. Enable both apps under **Device Control and Data Access** or **Accessibility**, depending on your macOS version. If prompted, select **Quit & Reopen**.
5. Run `amp runner desktop status` again in the VM.

## Manage the runner

Use separate Git worktrees under `~/code` for concurrent threads. Run the following commands on the host. Updates to the golden VM do not affect existing clones.

- After the Mac restarts, unlock the host and sign in. Run `runner/mac-runner.sh start "$name"`. VMPal's **Start at Login** skips the capacity check.
- To release CPU and memory, run `runner/mac-runner.sh stop "$name"`. Amp does not pause the VM when idle.
- Before you apply plist changes, wait for active turns to finish. Run `runner/mac-runner.sh setup "$name"` to restart the runner.
- To update tools, run `runner/mac-runner.sh tools "$name"`. The [mise configuration](../runner/guest/mise.toml) installs `tmux` for **Terminal** and checks the `serve-sim` version hourly.
- Before you update Xcode, check VMPal for 30 GB free under the 128 GB disk limit. The guest can report more space. Run `runner/mac-runner.sh xcode "$name"`. If the guest lacks an iOS runtime, the download can install one on the host too.
- To permanently remove the VM, its files, and its Amp sign-in, run `runner/mac-runner.sh delete "$name"`.
