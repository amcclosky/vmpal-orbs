# Handoff: vmpal-mini, a self-hosted Amp orb provider on VMPal (2026-12-09, updated 2026-12-10)

You're taking over this project from a Claude Code session. Its full transcript, with every command,
result and decision, is:

    /Users/amcclosky/.claude/projects/-Users-amcclosky-scratch/16ffd4d0-4819-4a6f-b0d1-e87a4c435ed3.jsonl

It's JSONL (one message per line). Search it with `grep`/`jq` rather than reading it whole: it's long.

## Goal
Run Amp orbs as full VMPal VMs on this Mac (Apple Silicon), as the self-hosted orb provider named
**vmpal-mini** (https://ampcode.com/docs/orbs/self-hosted), matching Amp-hosted orbs as closely as possible.

## Where things are (all under ~/scratch/vmpal-orbs/)
- `dispatch.sh`: the provider's lifecycle script (spawn/pause/delete). Spawn = APFS clone of a golden VM
  (env `DEFAULT_GOLDEN`, else `orb-golden-b`), write ORB_TOKEN/AMP_URL, start `amp-headless-bootstrap`.
  Pause = VMPal suspend (memory kept), or a project snapshot VM when Amp asks for one.
- `seal-identity.sh`: resets machine-id, SSH host keys, Docker engine ID, env files before cloning.
- `golden-b/`: **option B, current**. Debian 13 (VMPal OS) + Ansible recipe rebuilt from the orb image's
  build history; only Amp's own pieces (rootfs layer, install-tools.sh, amp-wayland, smoke test) are
  taken from the image by layer digest. `README.md` there explains everything; `build-golden-b.sh <vm>
  [--create]` builds, removes Ansible, seals and shuts down; `fetch-upstream.py --check` exits 10 when
  Amp changes what B depends on.
- `compare/`: `orb-inventory.sh` (run in an orb: sys|env|svc|pkgs|mem|after) and `FINDINGS.md`
  (Amp-hosted a1.small/a1.medium vs vmpal-mini).
- `PROPOSAL.md`: the original proposal and end-to-end results (from option C, now retired: its
  `provision-golden.sh` and `orb-golden` VM are gone; the script is in Git history).
- `orb-lifecycle-test/`: a test project with `.agents/setup`, `.agents/resume`, a service and portal.

## Current state
- The provider runs as a launchd user agent, `com.amcclosky.vmpal-orbs.provider`
  (`~/Library/LaunchAgents/com.amcclosky.vmpal-orbs.provider.plist`). It starts at login and restarts if it
  exits. The agent runs `run-provider.sh`, which reads `AMP_ORB_PROVIDER_TOKEN` from
  `~/.config/vmpal-orbs/provider-token` (private: never print it), sets `DEFAULT_GOLDEN=orb-golden-b`, and
  execs `amp orb provider dispatch.sh`. Log: `~/Library/Logs/vmpal-orbs/provider.log`. The provider updates
  amp and restarts itself in place.
  - Status: `launchctl print gui/$(id -u)/com.amcclosky.vmpal-orbs.provider`
  - Restart: `launchctl kickstart -k gui/$(id -u)/com.amcclosky.vmpal-orbs.provider`
  - Stop and disable: `launchctl bootout gui/$(id -u)/com.amcclosky.vmpal-orbs.provider`
  - Start again: `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.amcclosky.vmpal-orbs.provider.plist`
  Don't also start one by hand: two providers on one token each start their own orbs.
- VMPal CLI: `/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli`
  (`list`, `info --json`, `exec <vm> [--admin] -- cmd`, `cp`, `start`, `stop`, `set`). VMPal's MCP tools
  do the same.
- `orb-golden-b` is built, sealed and tested on real threads: bootstrap, git 2.53 (trixie-backports),
  Node 26.13.1, Python 3.11.6, Docker, Desktop + agent-browser, Terminal, cgroup validator.
- Matched to Amp-hosted orbs today: no swap, Docker installed but off at boot, no Chromium in the golden
  VM (Amp's `/opt/amp-desktop/install-app` installs Debian chromium on arm64 at first Desktop start; it
  picks the browser by architecture, so Google's arm64 Chrome repo doesn't change it), and a drop-in
  `amp-workload.slice.d/zz-vmpal-no-memory-high.conf` setting `MemoryHigh=infinity` (Amp's bootstrap
  writes a MemoryHigh below MemoryMax on self-hosted orbs; with no swap a runaway command hung instead
  of being OOM-killed).
- **`orb-golden-b-new` (2026-12-10) is built and tested but not in use yet.** Same recipe plus: root
  shrunk to the 64 GB disk limit (guest sees 57.6 GB, was 922 GB; swap partition gone), VMPal OS's GNOME
  packages purged (1124 -> 819; hosted 819) with GNOME's home folders, `/tmp` on disk, no LLMNR/mDNS, no
  apt-daily timers, `/opt/git/bin` and `/opt/imagemagick/bin` linked to Debian's git and magick. Tested on
  four real threads (inventory, Docker and memory OOM, Desktop with agent-browser and Terminal's
  websocat/ssh/tmux, portal and `.agents/setup` with a project snapshot); details in
  `compare/FINDINGS.md` and `golden-b/README.md`. Switching means `DEFAULT_GOLDEN=orb-golden-b-new` in
  `run-provider.sh` and a restart of the agent (ask the user first).
- Security fix today: VMPal's defaults had shared `~/Downloads` read-write plus clipboard, drag and drop,
  GPU and local network into `orb-golden-b` and its orbs. All off now; `build-golden-b.sh` enforces it.

## Open items (ask the user before doing any of these)
- Network isolation: orbs can reach this Mac and the LAN. Proposed `pf` rules on the Mac, not written;
  needs the user's OK (it changes the Mac's firewall).
- Switch the provider to `orb-golden-b-new`, then keep `orb-golden-b` until the new one has served real
  threads.
- VMs left from the 2026-12-10 testing: `orb-golden-b-dev` (a clone of `orb-golden-b` used to develop the
  changes; not needed) and four suspended test orbs (`amp-01a25e2a-…`, `amp-01a25e4c-…`, `amp-01a25e49-…`,
  `amp-01a25cbc-…`) whose threads are archived. Delete them only with the user's OK.
- The orb-lifecycle-test project's snapshot (`orb-snap-snap-e72161fa-…`) was taken from a test orb on
  `orb-golden-b-new`, so that project's next thread starts from the new golden even before the switch.
- Hosted orbs have `fonts-noto-cjk`, `fonts-noto-color-emoji` and `fonts-freefont-ttf` (their newer
  template); ours have none of them, so Chinese text in the Desktop's Chromium shows as boxes. Adding them
  to `apt_extra` in `golden-b/ansible/golden.yml` is a one-line change.

## Cleanup on 2026-12-10
Every VM except `orb-golden-b` was deleted: `orb-golden`, all test orbs (`amp-*`), snapshot VMs
(`orb-snap-*`), `amp-test-0001`, `fedora-test*` and `orb-agentos*`. Their 12 test threads are archived,
not deleted; a message to one makes the provider clone a fresh orb from `orb-golden-b`. The
orb-lifecycle-test project's snapshot record in Amp was deleted too (`amp projects snapshots delete`),
so its next thread runs `.agents/setup` from `orb-golden-b`. Deleting a thread in Amp makes the provider
delete its orb.

## Rules the user set
Don't delete VMs, change firewall or account settings, or publish anything without asking. Keep the
provider token and the user's email private.
