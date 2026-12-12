# Set up Linux orbs on a Mac

If the Mac already hosts orbs, run `provider/status.sh` in the existing checkout. If the checks pass, [add a provider](#add-a-provider) without rebuilding the host.

## Prepare the Mac

1. Install [VMPal](https://vmpal.com/download) in `/Applications` on an Apple Silicon Mac.
2. Install Python 3, Go, and the [Amp CLI](https://ampcode.com/docs/cli). Check that the `PATH` in [provider/run.sh](../provider/run.sh) includes the directory that contains `amp`.
3. Clone the repository where you plan to keep it. The LaunchAgents use absolute paths. Run the remaining commands at the repository root in the same shell.
4. [Set the host limits](#set-capacity) before you start any providers.
5. Build and start the [network proxy](network.md):

	```sh
	netproxy/build.sh
	launchd/install.sh netproxy
	```

6. [Build the golden VM](golden.md#build-a-candidate), the template for new orbs. Run the lifecycle tests in that step.
7. After the tests pass, set the fallback for `DEFAULT_GOLDEN` in `provider/run.sh` to the VM name. Leave the golden VM shut down.

## Set capacity

Compare the [default limits](provider-reference.md#mac-capacity) with the Mac's CPUs, memory, and free disk space. Reserve memory for macOS. Include other VMs and a separate snapshot pool for each provider.

If you need different limits, export them before `exec` in `provider/run.sh`. For example, to reserve 8 GB on a Mac with 16 GB of RAM, use `export MAX_ORB_MEMORY_GB=8`. Pass the same limits to `provider/status.sh` and the macOS runner.

## Add a provider

Use one token per provider. Never paste a token into chat or include it in a command.

1. Choose an unused local name. Start with a letter. Use letters, digits, dots, underscores, or hyphens. Avoid the reserved default name in [provider/providers.sh](../provider/providers.sh).
2. In Amp, open **Settings** and select **Orbs**, then **Add Provider**. For a workspace, open **Workspace Settings** as an admin and select **Orbs**, then **Add Orb Provider**.
3. Keep the one-time token on screen. In your Mac terminal, replace `personal` with your local name. Paste the token at the hidden prompt and press Return.

	```sh
	name=personal
	mkdir -p ~/.config/morbs/providers
	chmod 700 ~/.config/morbs ~/.config/morbs/providers
	bash -c '
		umask 077
		set -C
		IFS= read -rs -p "Provider token: " token &&
			test -n "$token" && printf "%s\n" "$token" > "$1"
	' _ "$HOME/.config/morbs/providers/$name.token"
	```

4. Check that the file has mode `600` and contains data. If the file already exists, the command refuses to overwrite it. Resolve any error before you continue.
5. Start only the new provider. Check the output for `PROBLEM`:

	```sh
	launchd/install.sh "provider:$name"
	provider/status.sh
	```

6. In the provider's **Edit** dialog, add the [orb sizes](provider-reference.md#orb-sizes) that fit the Mac. Choose a default size. Enable **Idle Orb Cleanup** to reclaim disk space.
7. Select the provider in a new Amp thread. Run `uname -m` in the orb and check for `aarch64`. In a morbs checkout, run `bash tools/orb-check.sh`.

## Operations

Run only one `amp orb provider` process per token. After a reboot, unlock the Mac and sign in to start the LaunchAgents.

To restart services after a [disk boot](provider-reference.md#mac-jobs-and-recovery), put the startup commands in `.agents/resume`.

### Restart a provider

Wait for active jobs to finish. Set `name` to the local provider name, then run:

```sh
agent="gui/$(id -u)/com.amcclosky.morbs.provider.$name"
launchctl print "$agent"
launchctl kickstart -k "$agent"
provider/status.sh
```

If you changed the plist, run `launchd/install.sh "provider:$name"` instead. The installer leaves an unchanged, loaded agent alone.

To remove the provider, run `launchctl bootout "$agent"`. Remove the matching plist in `~/Library/LaunchAgents/` and the token file.

### Diagnose a disconnected orb

1. On the Mac, run `provider/status.sh`. Check `provider.<name>.log` and `netproxy.log` in `~/Library/Logs/morbs/`.
2. Compare the VM's vsock target with the [proxy socket](network.md#host-socket). Keep any directory symlink that a clone or snapshot needs to reach the socket.
3. In the orb, run `journalctl -u gvforwarder -u systemd-networkd`. If `tap0` lacks an address, run `sudo systemctl restart gvforwarder`.
4. Run `bash tools/orb-check.sh` in the orb. If the address disappears again, check `10-tap0.link` in the golden VM.

### Update the network proxy

Run `netproxy/build.sh` to test the filter and build both binaries. If `gvforwarder` changed, [update the golden VM](golden.md) too.

**Restarting the proxy interrupts connections for every Linux orb on the Mac.** When you can interrupt traffic, run:

```sh
launchctl kickstart -k "gui/$(id -u)/com.amcclosky.morbs.netproxy"
```

After the guests reconnect, check `provider/status.sh`.
