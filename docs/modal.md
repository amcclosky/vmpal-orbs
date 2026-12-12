# Linux orbs on Modal

Each Amp orb runs in an x64 Modal Sandbox with the VM runtime. A separate provider container handles Amp jobs, even when no orbs are active. **Use one Modal environment per provider.** Providers in the same environment can share a cached image and delete it out from under each other.

## Deploy a provider

Use a Python 3 virtual environment on a machine or orb with Modal access. From the repository root, run `python -m pip install modal==1.7.0`. If needed, sign in with `modal token new`. Check access with `modal environment list`.

1. Set `ORBS_PROVIDER` to a name of 1–40 lowercase letters, digits or hyphens. Set `MODAL_ENVIRONMENT` to a dedicated environment. Replace both placeholders and skip the create command if the environment exists.

   ```sh
   export ORBS_PROVIDER='<name>'
   export MODAL_ENVIRONMENT='<env>'
   modal environment create "$MODAL_ENVIRONMENT"
   ```

2. In Amp, open **Settings → Orbs → Add Provider**, or **Workspace Settings → Orbs → Add Orb Provider** as an admin. Copy the token directly into the Modal dashboard's **Secrets** panel in the chosen environment. Name the secret `morbs-<name>-token` and use the key `AMP_ORB_PROVIDER_TOKEN`. Keep the value out of files, chat and shell history.
3. Confirm the secret name, deploy and check the provider call:

   ```sh
   modal secret list -e "$MODAL_ENVIRONMENT"
   modal deploy -e "$MODAL_ENVIRONMENT" modal/app.py
   python modal/app.py status
   ```

4. Allow up to five minutes for `keepalive`. Status reports a running or queued call, so also check that Amp shows the provider online. In **Edit**, add the [orb types](#sizes-and-cost), choose `medium` as default and enable **Idle Orb Cleanup**. Seven days matches the memory snapshot lifetime. Start a thread on the provider and run `uname -m` (expect `x86_64`).

## Sizes and cost

The [size file](../modal/orb-types) defines hard limits. The sandbox requests half of each limit. Modal bills by the second for the greater of requested and actual usage. One Modal core corresponds to two vCPUs.

| Type | CPU limit (cores) | Memory limit (GiB) |
| --- | ---: | ---: |
| `small` | 1 | 4 |
| `medium` | 2 | 8 |
| `large` | 4 | 16 |
| `xxlarge` | 8 | 32 |
| `3xlarge` | 8 | 44 |

Budget separately for the preemptible provider (0.125 cores and 512 MiB) and snapshot storage. Paused orbs use no sandbox compute. Check [Modal pricing](https://modal.com/pricing) before deploying.

## Operations

Keep both variables set in your shell. A redeploy leaves the current provider call running. Run `python modal/app.py restart` between jobs to pick up the deployment. The [app](../modal/app.py) limits the provider to one container. `keepalive` checks every five minutes and starts a call if none is running or queued.

- Inspect the `provider` function logs under `morbs-<name>` and the thread's setup log. Find orbs in **Sandboxes** by the `orb` tag. Unknown sizes, scheduling failures and the `MAX_RUNNING_ORBS` limit (10 by default) return exit 3.
- To stop the app, pause active orbs first so they save their disks. Run `modal app stop -e "$MODAL_ENVIRONMENT" "morbs-$ORBS_PROVIDER"`.
- To test [dispatch.py](../modal/dispatch.py), use a separate throwaway environment: `MODAL_ENVIRONMENT='<verify-env>' python modal/verify.py`. The suite creates billable resources and cleans up its test app.

## What survives a pause

The dispatcher starts Docker and Amp directly because the sandbox lacks systemd. A pause saves the disk, then attempts a memory snapshot. A project snapshot uses a second sandbox to strip thread credentials from a copy. The pool retains the 25 most recently used images by default. A new orb uses a matching project snapshot or the base image.

Memory snapshots are experimental on the VM runtime. If restoration fails, the boot image disappears or the seven-day memory chain has less than an hour left, the orb boots from disk. Use `.agents/resume` to restart services. Modal rewrites `/etc/hosts`, so the dispatcher restores missing entries for portals.

Every 15 minutes, maintenance checkpoints disks, stops unclaimed sandboxes and attempts to move 23-hour-old orbs to fresh sandboxes before the 24-hour limit. A crash can lose work since the last successful checkpoint. The `morbs-<name>-state` volume holds disk and snapshot records and the default image digest. Maintenance checks Amp's image every six hours, refreshes it on runtime changes or after seven days, and retains replaced images for eight days. Custom images bypass this pinning.

## Known gaps

- Private and metadata addresses time out. Only public destinations are reachable.
- Each memory resume can leave a defunct `tini` process because PID 1 does not reap it.
- Memory snapshots expire automatically and cannot be deleted on demand. A crash between disk capture and recording can leave an unlisted disk snapshot.
- Terminal, project snapshots from a real `.agents/setup` and 23-hour rotation still need verification in Amp threads.
