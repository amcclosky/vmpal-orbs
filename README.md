# morbs: MacOS and Modal Orbs

**morbs** gives you self-hosted [Amp orb providers](https://ampcode.com/docs/orbs/self-hosted) and a scripted macOS [Amp runner](https://ampcode.com/docs/cli/runners). Run Linux orbs on your own Apple Silicon Mac with [VMPal](https://vmpal.app), run them elastically in the cloud on [Modal](https://modal.com) Sandboxes, or boot a macOS VM runner with Xcode and the iOS Simulator for Apple-platform work.

## What morbs offers

| Option | Runs on | Best for | Key traits |
|---|---|---|---|
| **Mac Linux orb provider** (personal or workspace) | Apple Silicon Mac (VMPal VMs) | Zero per-hour cloud cost, full systemd + Docker VMs, running multiple personal/workspace providers on one Mac | Full arm64 Debian 13 VMs, memory kept on pause, internet-only egress via `vmpal-netproxy`, isolated project snapshot pools per provider |
| **Modal orb provider** (personal or workspace) | [Modal](https://modal.com) Sandboxes | Elastic cloud capacity, team-wide workspace orbs with no Mac to maintain, sizes up to `3xlarge` | VM-runtime x64 sandboxes from Amp's orb image, memory (up to 7 days) + disk snapshots, pay-per-second billing, preemptible provider container (~$7/month idle) |
| **macOS VM Amp runner** | Apple Silicon Mac (VMPal macOS VM) | Xcode builds, iOS Simulator, and macOS-native testing (Amp orbs are Linux-only) | Scripted golden VM with Xcode, iOS Simulator, Portal, Desktop (with Screen Recording & Accessibility pre-granted), Terminal, Secrets, and optional workspace sharing |

## Onboarding with Amp

The fastest way to set up any piece of morbs on a fresh Mac or Modal account is to satisfy its prerequisites, open an Amp thread, and paste the matching setup prompt below.

For Mac setups, run the Amp thread directly on the target Apple Silicon Mac (for example with `amp` in a terminal). For Modal setups, you can run the thread from any machine or orb that has the Modal CLI configured.

> **Keep tokens out of chat.** Never paste an Amp provider token (`aop_live_…`) or Modal token into a thread. Each prompt instructs Amp to pause so you can store the credential directly in a `chmod 600` file or a Modal Secret.

### 1. Mac Linux orb provider (personal)

**Prerequisites**
- An Apple Silicon Mac (16 GB+ RAM; 32 GB+ recommended for running several orbs at once) with 100 GB+ free disk space
- [VMPal](https://vmpal.app) installed in `/Applications/VMPal.app`
- [Homebrew](https://brew.sh), Go (`brew install go`), and the [Amp CLI](https://ampcode.com/install)
- An Amp account (you will create a provider token in **Settings → Orbs → Add Provider**)

**Prompt to copy**

```text
Set up a personal morbs Linux orb provider on this Mac from https://github.com/amcclosky/vmpal-orbs.

Read README.md, docs/mac-provider.md, docs/golden.md, and docs/network.md first, then walk me through the setup end to end:
1. Check prerequisites on this Mac: Apple Silicon, VMPal CLI (/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli), Homebrew, Go, Python 3, and the Amp CLI. Install Go with Homebrew if missing.
2. Clone the repository (ask where if not already cloned) and build vmpal-netproxy and gvforwarder with `netproxy/build.sh`.
3. Build a fresh Linux golden VM with `golden/build.sh orb-golden-$(date +%Y%m%d) --create`, then update `DEFAULT_GOLDEN` in `provider/run.sh` to match it.
4. Check this Mac's CPU cores, RAM, and free disk space, and set `MAX_ORB_CPUS` and `MAX_ORB_MEMORY_GB` in `provider/run.sh` so macOS keeps at least 8 GB of RAM free. Adjust `provider/orb-types` if this Mac can fit larger types or should cap at smaller ones.
5. Do not ask me to paste any secret into this thread. Tell me to open Amp's Settings -> Orbs -> Add Provider, create a personal provider, and save the `aop_live_...` token directly into `~/.config/vmpal-orbs/providers/personal.token` with mode 600 (giving me the exact `mkdir`/`chmod`/write steps to run locally). Wait for me to confirm it is saved.
6. Run `launchd/install.sh` to install and start both `vmpal-netproxy` and the `personal` provider launchd agents.
7. Tell me to finish the Amp web UI setup on the provider's Edit dialog: add the orb types from `provider/orb-types` (`small`, `medium`, `large`) with `medium` as default, and turn on Idle Orb Cleanup.
8. Verify the installation with `provider/status.sh` and `provider/verify-lifecycle.sh`, and report the results.
```

### 2. Mac Linux orb provider (workspace or additional account)

One Mac can serve multiple Amp orb providers at once (for example, a personal provider plus a workspace provider). They share `vmpal-netproxy`, the golden VM, and the Mac's CPU/RAM/disk guardrails, while each provider gets its own launchd agent, log, and isolated project snapshot pool.

**Prerequisites**
- An Apple Silicon Mac already set up with morbs (or the prerequisites from #1 if starting fresh)
- Workspace Admin access in Amp (for a workspace provider: **Workspace Settings → Orbs → Add Orb Provider**) or a second Amp account

**Prompt to copy**

```text
Add a workspace (or additional account) morbs Linux orb provider on this Mac using https://github.com/amcclosky/vmpal-orbs.

Read docs/mac-provider.md (especially "Several providers on one Mac") and provider/providers.sh first, then set it up:
1. Check whether this Mac already has the repo, built `netproxy/bin/vmpal-netproxy`, a built Linux golden VM (`DEFAULT_GOLDEN` in `provider/run.sh`), and running `com.amcclosky.vmpal-orbs.netproxy`. If any of those are missing on a fresh Mac, set them up first (Go, `netproxy/build.sh`, `golden/build.sh orb-golden-$(date +%Y%m%d) --create`, `DEFAULT_GOLDEN`, and Mac CPU/RAM limits in `provider/run.sh`).
2. Ask me for a short local name `<name>` for this provider (letters, digits, `.`, `_`, `-`; for example the workspace slug).
3. Do not ask me to paste the token into this thread. Tell me to create the provider in Amp (Workspace Settings -> Orbs -> Add Orb Provider as a workspace admin, or personal Settings -> Orbs -> Add Provider for another account) and save the `aop_live_...` token directly to `~/.config/vmpal-orbs/providers/<name>.token` with mode 600. Wait for me to confirm it is saved.
4. Check available disk space against the snapshot pool budget (~5 GB per snapshot, default `KEEP_SNAPSHOTS=25` per provider) and warn me if `KEEP_SNAPSHOTS` should be lowered for this Mac.
5. Run `launchd/install.sh netproxy provider:<name>` so the new provider starts without disrupting any existing providers on this Mac.
6. Remind me to add the orb types (`small`, `medium`, `large`) and turn on Idle Orb Cleanup in the new provider's Edit dialog on ampcode.com.
7. Run `provider/status.sh` to confirm the new agent, netproxy, and snapshot pool are healthy.
```

### 3. Modal orb provider (personal or workspace)

Run self-hosted orbs in [Modal](https://modal.com) Sandboxes with no local hardware. Each provider lives in its own Modal environment, runs a preemptible provider container (~$7/month), and bills running orbs by the second.

**Prerequisites**
- A [Modal](https://modal.com) account authenticated locally (`modal token new`)
- Python 3 with the `modal` 1.7 SDK (`pip install modal==1.7.0`)
- An Amp orb provider token (**Settings → Orbs → Add Provider** for personal, or **Workspace Settings → Orbs → Add Orb Provider** as a workspace admin)

**Prompt to copy**

```text
Set up a morbs orb provider on Modal from https://github.com/amcclosky/vmpal-orbs.

Read docs/modal.md, modal/app.py, modal/dispatch.py, and modal/orb-types first, then set it up end to end:
1. Check prerequisites: Python 3, `modal==1.7.0`, and active Modal CLI authentication (`modal profile current`). If Modal isn't authenticated yet, guide me through `modal token new`.
2. Ask me for two short names: the provider name `<name>` (lowercase letters, digits, hyphens, e.g. `my-team` or `personal`) and a dedicated Modal environment `<env>` for this provider (each provider needs its own Modal environment so image cleanup never collides). Create the Modal environment with `modal environment create <env>` if it doesn't exist.
3. Do not ask me to paste the Amp provider token into this thread or write it to disk. Guide me to create the provider in Amp (personal Settings -> Orbs -> Add Provider, or Workspace Settings -> Orbs -> Add Orb Provider as a workspace admin) and store the `aop_live_...` token straight into a Modal Secret in environment `<env>` named `amp-orbs-<name>-token` with key `AMP_ORB_PROVIDER_TOKEN` (either in the Modal dashboard or by running `modal secret create -e <env> amp-orbs-<name>-token AMP_ORB_PROVIDER_TOKEN=...` locally). Wait for me to confirm the secret exists.
4. Verify the secret exists in `<env>` with `modal secret list -e <env>` (without printing its value), then deploy with `ORBS_PROVIDER=<name> modal deploy -e <env> modal/app.py`.
5. Tell me to configure the provider's Edit dialog in Amp: add orb types `small`, `medium`, `large`, `xxlarge`, and `3xlarge` with `medium` as default, enable Idle Orb Cleanup (7 days, matching Modal's memory snapshot lifetime), and turn on Public Portals if desired.
6. Check that the provider started with `ORBS_PROVIDER=<name> MODAL_ENVIRONMENT=<env> python modal/app.py status` (keepalive launches it within 5 minutes). Ask if I also want to run the lifecycle verification suite in a separate throwaway Modal environment (`MODAL_ENVIRONMENT=<verify-env> python modal/verify.py`, ~6 minutes, a few cents — keep it out of `<env>` so it never collides with the live provider's pinned base images).
```

### 4. macOS VM Amp runner (Xcode & iOS Simulator)

Amp orbs are Linux-only. For macOS and iOS development, morbs builds a scripted macOS golden VM in VMPal and clones it into a persistent [Amp runner](https://ampcode.com/docs/cli/runners) with Xcode, an iOS Simulator runtime, Homebrew, mise-managed CLI tools, and the Portal, Desktop, and Terminal tabs enabled.

> **Workspace sharing & Apple licensing:** The runner LaunchAgent enables `--share` by default, which shares the VM with the signed-in account's workspace. Apple's licence allows macOS VMs for development and testing, and whether sharing a macOS VM across a workspace fits that licence isn't settled (see [docs/mac-runner.md](docs/mac-runner.md#limits)). Remove `--share` during setup if you want a personal-only runner.

**Prerequisites**
- An Apple Silicon Mac with [VMPal](https://vmpal.app) installed
- `/Applications/Xcode.app` installed on the host Mac (copied into the VM so the VM needs no Apple ID)
- ~150 GB+ free disk space (for the ~25 GB macOS IPSW cache, ~8 GB iOS Simulator runtime cache, and VM disk)
- An Amp account for device login inside the VM

**Prompt to copy**

```text
Set up a macOS VM Amp runner on this Mac using morbs (https://github.com/amcclosky/vmpal-orbs).

Read docs/mac-runner.md, runner/build-golden.sh, runner/mac-runner.sh, runner/guest/mise.toml, and runner/guest/com.vmpal-orbs.amp-runner.plist first, then set it up end to end:
1. Check prerequisites on this Mac: Apple Silicon, VMPal CLI (/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli), `/Applications/Xcode.app`, free disk space (~150 GB+ recommended), and CPU/RAM headroom (the VM uses 4 CPUs and 8 GB by default, and macOS allows at most 2 running macOS VMs at once).
2. Ask me two quick questions before creating the runner:
   - What runner name to use (default `vmpal-mac-runner`).
   - Whether this runner should be personal-only or shared with my workspace (`--share` is on by default in `runner/guest/com.vmpal-orbs.amp-runner.plist`; remind me that Apple's licence question around sharing a macOS VM with a workspace isn't settled, and that the VM uses VMPal's shared NAT which can reach this Mac and its LAN). If personal-only, remove `--share` from the plist.
3. Build the macOS golden VM with `runner/build-golden.sh mac-runner-golden-$(date +%Y%m%d)`. This downloads Apple's macOS IPSW (~25 GB), installs macOS, sets up VMPal Tools, passwordless sudo, the Amp CLI, mise tools/Homebrew/serve-sim, Xcode + the iOS Simulator runtime from this Mac, and grants Screen Recording and Accessibility for the Desktop tab. If VMPal Tools or System Settings permissions need UI interaction, handle them with `vmpal ui` or tell me what to click on the VM screen.
4. Update `MAC_RUNNER_GOLDEN` (and `MAX_ORB_CPUS` / `MAX_ORB_MEMORY_GB` if needed for this Mac) in `runner/mac-runner.sh` to point to the new golden VM.
5. Clone and start the runner with `runner/mac-runner.sh create <runner-name>`. When `amp login` prints the device-login URL and code, show them to me and wait while I approve the sign-in in my browser.
6. Verify with `runner/mac-runner.sh status <runner-name>` and confirm `amp runner desktop status` reports Allowed for both Screen Recording and Accessibility. Remind me that the VM won't auto-start after a Mac reboot unless configured (`docs/mac-runner.md#after-the-mac-restarts`).
```

## Documentation

| Document | Covers |
|---|---|
| [docs/mac-provider.md](docs/mac-provider.md) | Mac Linux orb provider: architecture, Amp job mapping, failure recovery, orb types, capacity limits, running multiple providers, operations, and known gaps |
| [docs/golden.md](docs/golden.md) | Building and updating the Debian 13 arm64 golden VM, package parity with Amp's image, and `--check` upstream tracking |
| [docs/network.md](docs/network.md) | `vmpal-netproxy`: vsock internet-only egress filtering, blocked IP ranges, guest limits, and operations |
| [docs/modal.md](docs/modal.md) | Modal Sandboxes orb provider: architecture, image digest pinning, costs, deployment, operations, and known gaps |
| [docs/mac-runner.md](docs/mac-runner.md) | macOS VM Amp runner: scripted golden build, mise tools, Xcode & iOS Simulator, Desktop TCC grants, network trade-offs, and Apple licensing note |
| [docs/hosted-comparison.md](docs/hosted-comparison.md) | Side-by-side comparison of Amp-hosted orbs and morbs Mac VMPal orbs |
| [docs/history.md](docs/history.md) | Chronological record of design decisions |

## Repository layout

| Directory | Purpose |
|---|---|
| `provider/` | Mac orb provider (`run.sh`, `dispatch.sh`, `providers.sh`, `orb-types`, `status.sh`, `verify-lifecycle.sh`) |
| `golden/` | Linux golden VM builder (`build.sh`, `fetch-upstream.py`, Ansible playbook) |
| `netproxy/` | Go vsock network proxy (`vmpal-netproxy` + Linux `gvforwarder` + unused macOS `macfwd`) |
| `launchd/` | macOS LaunchAgent plists and `install.sh` for netproxy and Mac providers |
| `modal/` | Modal Sandboxes orb provider (`app.py`, `dispatch.py`, `orb-types`, `verify.py`) |
| `runner/` | macOS VM Amp runner (`build-golden.sh`, `mac-runner.sh`, guest config, optional `pf`/`macfwd` network isolation) |
| `tools/` | In-orb diagnostics (`orb-check.sh`, `orb-inventory.sh`) |
| `docs/` | Detailed technical documentation |

## License

[MIT](LICENSE)
