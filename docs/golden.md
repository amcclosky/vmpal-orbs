# Update the Linux golden VM

Build a separate VM so the [Mac provider](mac-provider.md) can keep serving threads during the update. For a first installation, [prepare the Mac](mac-provider.md#prepare-the-mac) first.

## Check for updates

At the repository root, run `golden/fetch-upstream.py --check` or include the check in `provider/status.sh --check-upstream`.

Use the [fetcher's exit code](../golden/fetch-upstream.py) to decide whether to rebuild:

- `0`: Keep the current VM. The tracked inputs match `golden/upstream/MANIFEST.json`.
- `10`: Build a candidate. Amp changed a build step, an environment setting, or a tracked file.
- Any other code: Resolve the error before you rebuild.

Check base OS package updates separately. The fetcher tracks Amp's tool installer, root filesystem layer, Wayland stack, and smoke test. It ignores changes to timestamps or the Amp binary alone.

## Build a candidate

Allow 4 CPUs, 8 GB of RAM, and a 64 GB disk limit. Check that `morbs-netproxy` is running. The lifecycle suite creates and deletes test VMs.

1. Choose an unused VM name. Refresh the cached inputs and [build the VM](../golden/build.sh):

	```sh
	golden=orb-golden-$(date +%Y%m%d-%H%M)
	golden/fetch-upstream.py
	golden/build.sh "$golden" --create
	```

2. Leave the sealed VM shut down. Run `DEFAULT_GOLDEN="$golden" provider/verify-lifecycle.sh`.
3. For a first installation, [finish the host setup](mac-provider.md#prepare-the-mac) after the tests pass. For an existing provider, [test the candidate in a thread](#test-a-candidate) before you switch.

## Test a candidate

Choose an unarchived test thread on the provider. Check that the thread has no VM. In the same host shell, set `id` to the thread ID without `T-`.

1. Check that `amp-$id` is available:

	```sh
	vmpal() {
		/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli "$@"
	}
	vmpal list
	```

2. Run `vmpal clone "$golden" --name "amp-${id:?set the thread ID}"`.
3. Send the thread a message in Amp to start the clone. Avoid `amp threads continue -x` because it runs locally.
4. In the orb, run `bash tools/orb-check.sh` in a morbs checkout. Compare `sudo amp-validate-workload-cgroups` with the [expected differences](hosted-comparison.md#memory-limits).
5. Check project setup, Docker, a portal, **Desktop** with Chromium, and **Terminal**. Pause and resume the orb. Archive the test thread when you finish.
6. After approval, set the fallback for `DEFAULT_GOLDEN` in `provider/run.sh` to the candidate name. [Restart each affected provider](mac-provider.md#restart-a-provider) between jobs. Keep the prior VM for rollback.

## Retry a failed build

If the VM exists, omit `--create`. For changes to guest networking alone, use `--tags net`. For inspection, use `--no-seal`. Never select an unsealed VM as the default.

If the root partition fails to shrink, inspect `/run/initramfs/amp-orb-shrink-root.log` in the guest. Check the filesystem UUID and partition order. The [playbook](../golden/ansible/golden.yml) expects EFI, root, then swap.

If a helper or project setup fails, check its package requirements. Amp's public arm64 image uses Debian 12 packages. The golden VM runs Amp's installer on Debian 13.
