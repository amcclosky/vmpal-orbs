# Linux golden VM

The [Mac provider](mac-provider.md) clones a shut-down Debian 13 arm64 VM for each new orb without a valid project snapshot. For a first install, [prepare the Mac](mac-provider.md#prepare-the-mac). For an update, build a separate candidate so the provider can keep serving threads.

## Check for updates

From the repository root, run `golden/fetch-upstream.py --check`. Exit 0 means the tracked inputs match `golden/upstream/MANIFEST.json`. Exit 10 means refresh them and rebuild. Other errors need investigation.

The [fetcher](../golden/fetch-upstream.py) compares image build steps, environment settings and contents of Amp's tool installer, root filesystem layer, Wayland stack and smoke test. It ignores timestamp-only changes and releases that only replace the Amp binary. It does not track every base OS package update.

## Build a candidate

Choose an unused name. Allow 4 CPUs, 8 GB of memory and a 64 GB disk limit. Start [netproxy](network.md) before running the lifecycle suite.

```sh
golden=orb-golden-$(date +%Y%m%d-%H%M)
golden/fetch-upstream.py
golden/build.sh "$golden" --create
DEFAULT_GOLDEN="$golden" provider/verify-lifecycle.sh
```

The [builder](../golden/build.sh) fetches missing inputs automatically, but reuses a local manifest. The [playbook](../golden/ansible/golden.yml) runs inside VMPal OS, installs the tools and Amp services, removes the GNOME desktop and swap, and shrinks root to fit the disk cap. The build uses VMPal networking for downloads. Sealing clears machine identity and credentials, shuts down the VM and switches it to the proxy.

To retry an existing candidate, omit `--create`. Use `--tags net` for guest networking changes or `--no-seal` for inspection. Never select an unsealed VM as the default.

## Test a candidate

1. On an existing provider, choose an unarchived test thread without a VM. Set `id` to its thread ID without `T-`. Check the name is free, then clone the candidate on the host:

   ```sh
   vmpal() { /Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli "$@"; }
   vmpal list
   vmpal clone "$golden" --name "amp-${id:?set the thread ID}"
   ```

2. Message that thread in Amp. The dispatcher starts the existing clone. `amp threads continue -x` runs locally and cannot check the orb.
3. In the orb, run `bash tools/orb-check.sh` from a morbs checkout. Check project setup, Docker, a portal, Desktop with Chromium, Terminal and pause/resume. Review `sudo amp-validate-workload-cgroups` against the [hosted differences](hosted-comparison.md). Archive the test thread when finished.
4. After approval, set the fallback in `provider/run.sh` and [restart each affected agent](mac-provider.md#operations) between jobs. Keep the prior VM for rollback. Existing orbs keep their disks.

## Build limits

- The root shrink expects EFI, root and trailing swap. It stops on unexpected partitions and checks the filesystem UUID. Inspect `/run/initramfs/amp-orb-shrink-root.log` in the guest if it fails.
- Amp's public arm64 image uses Debian 12 packages. The golden uses Debian 13 packages and runs Amp's installer directly. A new helper or a project pinned to another Debian release may need extra packages. Check the smoke test and a real project before switching.
