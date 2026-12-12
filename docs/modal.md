# Deploy Linux orbs on Modal

Review [Modal costs and limits](provider-reference.md#modal-costs) before you deploy. Use a dedicated environment for each provider. If two providers share an environment, either provider can delete a cached image the other needs.

## Choose the environment

Run these commands at the repository root in a Python 3 virtual environment. Keep the same shell open for the deployment.

1. Install the SDK with `python -m pip install modal==1.7.0`.
2. If you need to sign in, run `modal token new`.
3. Run `modal environment list` to check access.
4. Choose a provider name with 1 to 40 lowercase letters, digits, or hyphens. Replace both placeholders:

	```sh
	export ORBS_PROVIDER='<name>'
	export MODAL_ENVIRONMENT='<env>'
	```

5. If the environment does not exist, run `modal environment create "$MODAL_ENVIRONMENT"`.

## Store the token in Modal

Keep the token out of chat, files, and shell history.

1. In Amp, open **Settings** and select **Orbs**, then **Add Provider**. For a workspace, open **Workspace Settings** as an admin and select **Orbs**, then **Add Orb Provider**.
2. In the Modal dashboard, select your dedicated environment. Open **Secrets**.
3. Create `morbs-<name>-token` with the name you set in `ORBS_PROVIDER`. Paste the Amp token into the value for `AMP_ORB_PROVIDER_TOKEN`.
4. Run `modal secret list -e "$MODAL_ENVIRONMENT"`. Check that the secret name matches.

## Deploy and test the provider

1. Run `modal deploy -e "$MODAL_ENVIRONMENT" modal/app.py`.
2. Allow up to five minutes for `keepalive` to start the provider. Run `python modal/app.py status`.
3. Check that Amp shows the provider online. The status command also counts queued calls.
4. In the provider's **Edit** dialog, add the [Modal orb sizes](provider-reference.md#orb-sizes). Choose `medium` as the default. Set **Idle Orb Cleanup** to seven days to match the memory snapshot lifetime.
5. Select the provider in a new Amp thread. Run `uname -m` in the orb and check for `x86_64`.

## Manage the deployment

In a new shell, [set both environment variables](#choose-the-environment) before you run any commands.

- To diagnose a failed start, check the thread's setup log and the `provider` function logs under `morbs-<name>`. Find the orb in **Sandboxes** by its `orb` tag.
- After a redeploy, wait for active jobs to finish. Run `python modal/app.py restart` to replace the current provider call.
- Before you stop the app, pause active orbs to save their disks. Run `modal app stop -e "$MODAL_ENVIRONMENT" "morbs-$ORBS_PROVIDER"`.
- To restart services after a [disk boot](provider-reference.md#modal-jobs-and-recovery), put the startup commands in `.agents/resume`.

## Test the dispatcher

The [lifecycle tests](../modal/verify.py) create billable resources. Use a separate throwaway environment so test cleanup cannot delete a provider's images. Replace `<verify-env>` with the test environment name:

```sh
MODAL_ENVIRONMENT='<verify-env>' python modal/verify.py
```
