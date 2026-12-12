# Working on morbs

- Start with the [setup prompts](README.md) and the guide for the component you change. On a provider Mac, launchd runs scripts from this checkout, so edits can affect active threads.
- Never print or commit provider tokens, Modal secrets or account emails. Keep workspace and machine names out of examples.
- Ask before deleting VMs, changing `DEFAULT_GOLDEN`, changing firewall or account settings, pushing or publishing.
- Run only one `amp orb provider` per token. On a Mac, [restart the LaunchAgent](docs/mac-provider.md#operations) with `launchctl kickstart` between jobs.
- After changes in `netproxy/`, run `netproxy/build.sh` for filter tests and both binaries.
- After changing `provider/dispatch.sh` or the Linux golden, run `provider/verify-lifecycle.sh` on the host Mac. [Test a candidate golden](docs/golden.md#test-a-candidate) in an orb thread before switching an existing provider. Archive test threads instead of deleting them.
- Give each [Modal provider](docs/modal.md) its own environment. Test `modal/dispatch.py` with `MODAL_ENVIRONMENT='<verify-env>' python modal/verify.py` in a separate throwaway environment.
- For the [macOS runner](docs/mac-runner.md), confirm sharing before `create` or `setup`. The guest plist enables `--share` by default.
