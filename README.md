# morbs: MacOS and Modal Orbs

Run [Amp orbs](https://ampcode.com/docs/orbs/self-hosted) on your Mac or in the cloud. For Xcode and iOS Simulator, use a persistent [macOS runner](https://ampcode.com/docs/cli/runners).

| Choose a setup | What you get |
| --- | --- |
| [Personal Mac provider](#personal-mac-provider) | One arm64 Debian VM per thread, with systemd and Docker |
| [Workspace or additional Mac provider](#workspace-or-additional-mac-provider) | The same Mac, with separate credentials and project snapshots per provider |
| [Modal provider](#modal-provider) | Personal or workspace Linux orbs in x64 cloud sandboxes, billed by usage |
| [macOS runner](#macos-runner) | One macOS VM that threads share across sessions |

**Copy one prompt into Amp.** For Mac setups, run the [Amp CLI](https://ampcode.com/docs/cli) on the target Apple Silicon Mac with [VMPal](https://vmpal.com/download) installed. For Modal, use any machine or orb with Python 3 and a [Modal account](https://modal.com). Keep credentials out of chat.

## Personal Mac provider

Plan for at least 16 GB of RAM and 100 GB of free disk space. Install Go and Python 3. [Manual setup](docs/mac-provider.md#prepare-the-mac)

```text
Set up a personal Linux orb provider on this Mac from https://github.com/amcclosky/morbs.
Follow docs/mac-provider.md. Check capacity, build and test the golden VM with
netproxy, and ask before changing the default. Wait while I save the token locally
as personal.token (mode 600). Never ask for it in chat or display it.
Install only provider:personal, check provider/status.sh, and walk me through
setting the orb sizes, idle cleanup and a test thread in Amp.
```

## Workspace or additional Mac provider

Workspace providers require an Amp workspace admin. You can start on a fresh Mac or [add a provider](docs/mac-provider.md#add-a-provider) to an existing host.

```text
Add a workspace or second-account Linux orb provider from https://github.com/amcclosky/morbs.
Follow docs/mac-provider.md. Reuse the Mac's golden and netproxy if available;
otherwise prepare the Mac first. Check space for another snapshot pool.
Ask for an unused local name and wait while I save its token locally (mode 600).
Never request or display the token in chat. Run launchd/install.sh provider:<name>
and provider/status.sh. Help me set sizes and idle cleanup and test the new provider.
```

## Modal provider

Use a dedicated Modal environment per provider. The provider container costs money even when no orbs are active. [Deployment guide](docs/modal.md)

```text
Set up a Modal orb provider from https://github.com/amcclosky/morbs using docs/modal.md.
Check modal==1.7.0 and CLI access. Ask for the Amp scope, provider name and a
dedicated Modal environment. Wait while I store the token in the Modal dashboard
as morbs-<name>-token, key AMP_ORB_PROVIDER_TOKEN. Never request or display its value.
Confirm the target and cost with me, deploy modal/app.py, then check status in
that environment. Help me set sizes and idle cleanup and start a test orb in Amp.
```

## macOS runner

Install Xcode on the Mac and allow about 150 GB of free space. **Workspace sharing is on by default.** Read the [network and licence limits](docs/mac-runner.md#limits) before sharing.

```text
Set up an Xcode runner on this Mac from https://github.com/amcclosky/morbs.
Follow docs/mac-runner.md. Check capacity and ask for a runner name. Explain
host and LAN access and the open Apple licence question. Remove --share from
the guest plist unless I choose workspace sharing. Build with runner/build-golden.sh,
then set MAC_RUNNER_GOLDEN for runner/mac-runner.sh create. Guide me through
VM permissions and device login. Verify runner status, Desktop grants and iOS runtimes.
```

[Linux VM build](docs/golden.md) · [Network](docs/network.md) · [Amp-hosted comparison](docs/hosted-comparison.md) · [MIT licence](LICENSE)
