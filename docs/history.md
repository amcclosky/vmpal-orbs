# History

Decisions that shaped morbs (originally `vmpal-mini`), newest first. Git history has the removed scripts and documents.

## 2026-12-10

- **The orbs' network moved to `vmpal-netproxy`** ([network.md](network.md)). Before, orbs used VMPal's
  shared NAT and could reach the host Mac and the LAN. `pf` rules on the Mac were proposed and rejected in
  favour of a filtering proxy over vsock. A prototype on one VM ran bootstrap, git, npm, pip, apt,
  Docker, the Desktop with Chromium, and a portal, and every private range was refused. The production
  version gives each orb its own network stack and was hardened after an independent review.
- **`orb-golden-20261210`** is the first golden built with the network over vsock, and the provider's
  golden from this day. Its tests found
  two older bugs, both fixed in the recipe: Docker containers on the default bridge had no network
  (VMPal Tools' networkd file ran DHCP on Docker's veths), and `python3 -m venv` found no standard
  library.
- **`orb-golden-20261210b`** fixes the network after a resume or a netproxy restart: `gvforwarder`'s
  redial made a new `tap0` with a random MAC address, which netproxy drops. `10-tap0.link` pins it.
- **Orb types** follow Amp's `a1` sizes, with a capacity limit for the host Mac ([mac-provider.md](mac-provider.md)).
- **Repo restructured**: `golden-b/` became `golden/`, the scripts moved into `provider/`, and the
  launchd plists are in the repo. `HANDOFF.md`, `PROPOSAL.md`, and `FINDINGS.md` became the README and
  `docs/`.
- **Golden closer to Amp-hosted orbs** (`orb-golden-b-new`, [hosted-comparison.md](hosted-comparison.md)):
  root shrunk to the 64 GB disk limit, GNOME purged (1124 packages to 819), `/tmp` on disk, no LLMNR
  or mDNS, no apt-daily timers, `/opt/git/bin` linked, and hosted's CJK and emoji fonts.
- **Agent OS VMs** were checked as an alternative network model: the guest has a plain virtio `eth0`
  and the NAT lives in VMPal's per-VM process, with no tun device to reuse.

## 2026-12-09

- **Golden option B** replaced option C. C unpacked a `docker export` of Amp's image into a VMPal OS
  VM. B follows the image's build steps with Debian 13 packages and takes only Amp's own pieces
  (rootfs layer, `install-tools.sh`, `amp-wayland`, smoke test) from the registry by layer
  ([golden.md](golden.md)).
- **First real threads** ran on vmpal-mini: bootstrap, tools, Docker, pause keeping memory,
  `.agents/setup` with a project snapshot, a portal, the Desktop and Terminal.
- **Fixes only real threads found**:
  - Amp runs agent commands with sudo's groups, so the docker group didn't apply: the Docker socket is
    mode 0666 (user already has passwordless root).
  - Clones shared `/etc/machine-id`, so two orbs got the same DHCP address: the golden and snapshots
    are sealed before cloning (`golden/ansible/files/seal-identity`).
  - Sealing must stop Amp's env watcher first, or it re-enables the executor in every clone.
  - Amp gives self-hosted orbs a MemoryHigh below MemoryMax; with no swap a runaway command was
    throttled forever. The golden sets `MemoryHigh=infinity`, as on hosted orbs.
  - VMPal's defaults shared `~/Downloads` read-write, the clipboard and a LAN card into the golden.
    `golden/build.sh` turns them off and checks.
- **The provider runs as a launchd agent**, reading its token at launch.
