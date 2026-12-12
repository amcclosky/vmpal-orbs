# morbs: macOS and Modal Orbs

Run [Amp orbs](https://ampcode.com/docs/orbs/self-hosted) on an Apple Silicon Mac or on Modal. Each thread gets its own Linux VM or sandbox. For Xcode and iOS Simulator, use a persistent [macOS runner](https://ampcode.com/docs/cli/runners).

Copy one prompt into Amp. Keep tokens out of chat.

## Set up a personal Mac provider

Install [VMPal](https://vmpal.com/download), Go, and Python 3. Allow at least 16 GB of RAM and 100 GB of free disk space. Start the [Amp CLI](https://ampcode.com/docs/cli) on the Mac that will host the [arm64 Debian VMs](docs/mac-provider.md).

```text
Set up a personal Linux orb provider on this Mac from https://github.com/amcclosky/morbs.
Follow docs/mac-provider.md. Check capacity and start netproxy. Build and test
the golden VM. Ask before changing DEFAULT_GOLDEN. Guide me through saving
personal.token locally with mode 600. Never request or display the token in chat.
Run launchd/install.sh provider:personal and provider/status.sh. Help me set
orb sizes and idle cleanup in Amp, then test the provider in a thread.
```

## Add a workspace or second account on a Mac

Run Amp on the host Mac. For a workspace provider, sign in as a workspace admin. Each [additional provider](docs/mac-provider.md#add-a-provider) gets its own token and project snapshots.

```text
Add a Linux orb provider for a workspace or another account from https://github.com/amcclosky/morbs.
Follow docs/mac-provider.md. Reuse the golden VM and netproxy if available.
On a fresh Mac, prepare the host first. Check disk space for another snapshot pool.
Ask me for an unused provider name. Wait while I save the token locally with mode 600.
Never request or display the token in chat. Run launchd/install.sh provider:<name>
and provider/status.sh. Help me set orb sizes and idle cleanup, then test the provider.
```

## Deploy a Modal provider

Use any machine or orb with Python 3 and a [Modal account](https://modal.com). Review [Modal costs](docs/provider-reference.md#modal-costs) before you [deploy the provider](docs/modal.md). You pay for the provider even when no x64 sandboxes run.

```text
Deploy a Modal orb provider from https://github.com/amcclosky/morbs using docs/modal.md.
Check modal==1.7.0 and CLI access. Ask whether the provider is personal or shared.
Confirm the name, dedicated Modal environment, and cost with me. Wait while I save
AMP_ORB_PROVIDER_TOKEN in the Modal secret morbs-<name>-token. Never display its value.
Deploy modal/app.py and check status in that environment. Help me set orb sizes
and idle cleanup in Amp, then start a test orb.
```

## Set up a macOS runner

Install VMPal and Xcode on an Apple Silicon Mac with about 150 GB of free disk space. **The runner shares the VM with your workspace by default.** Review [network access and Apple's licence](docs/mac-runner.md#limits) before you start Amp on the Mac.

```text
Set up an Xcode runner on this Mac from https://github.com/amcclosky/morbs.
Follow docs/mac-runner.md. Check capacity and ask for a runner name. Explain
network access and the open Apple licence question. Ask whether to share the VM.
For personal use, remove --share from the guest plist before creating the runner.
Run runner/build-golden.sh. Set MAC_RUNNER_GOLDEN for runner/mac-runner.sh create.
Guide me through permissions and login. Check runner status, Desktop, and iOS runtimes.
```

[Update the Linux golden VM](docs/golden.md) · [Mac network limits](docs/network.md) · [Compare Amp-hosted and Mac orbs](docs/hosted-comparison.md) · [MIT licence](LICENSE)
