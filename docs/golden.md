# The golden VM

`golden/` builds the VM every orb is cloned from. It follows Amp's orb image step by step with
**Debian 13 packages and upstream releases**, and takes only Amp's own pieces from the image's
registry, layer by layer, without Docker. The build passes Amp's own smoke test, and a second run
changes nothing.

**Current build: `orb-golden-20261210b`**, `orb-golden-20261210` with the recipe's tag `net` run again
for `10-tap0.link`, so tap0 keeps its MAC address when gvforwarder redials. `orb-golden-20261210` was
built from this recipe in 13 minutes with the network over vsock. Two orbs cloned from it ran at once (medium and small) and passed all 31 checks in
`tools/orb-check.sh`, then two real threads ran a portal, an npm project, the Desktop with
agent-browser, and Terminal's pieces. It is the provider's golden (`DEFAULT_GOLDEN` in
`provider/run.sh`); `orb-golden-b-new` before it had no network isolation.

Tested on real vmpal-mini threads: git 2.53, Node 26.13.1, Python 3.11.6, Docker, the Desktop with
Chromium installed at first start and driven by agent-browser, Terminal's websocat, ssh and tmux,
`.agents/setup` with a project snapshot, a portal, and every check in `amp-validate-workload-cgroups`
except `envd.service` (E2B's daemon, only on Amp-hosted orbs) and MemoryHigh (below).

Found while building: a fresh VM runs apt at first start (VMPal Tools), so the build waits for apt's
lock; Ansible needs apt's index refreshed before installing from backports; and VMPal OS's installer
adds a swap partition, which made `amp-workload.slice` swap instead of OOM-killing, so the playbook
turns swap off, as in Amp's orbs.

**Matched to Amp-hosted orbs (2026-12-09 and 2026-12-10)**, after comparing with hosted a1.small and
a1.medium orbs ([hosted-comparison.md](hosted-comparison.md)), and checked on real threads:
- **Docker is installed but off at boot** (`docker_start: off`). `sudo systemctl start docker` starts it;
  the socket is open to `user`.
- **No Chromium in the golden VM** (`apt_exclude`). `amp orb desktop ensure` installs it with apt on
  arm64 the first time the Desktop starts (about 6 s), as hosted x86_64 orbs fetch Google Chrome. Until
  then `agent-browser` has no browser. The smoke test's browser check is skipped for that reason.
- **No soft memory limit on agent work.** Amp's bootstrap gives self-hosted orbs `MemoryHigh` below
  `MemoryMax`; with no swap, a runaway command was throttled forever instead of killed. A drop-in sets
  `MemoryHigh=infinity`, as on hosted orbs: the same test is now OOM-killed at the limit and the agent
  keeps running. `amp-validate-workload-cgroups` reports this as a failure, as it would on hosted orbs.
- **The guest sees its real disk** (tag `disk`). VMPal OS installs on a 1 TB sparse image, which VMPal
  only caps at the VM's disk limit (64 GB), so the guest saw a 922 GB root and would have hit the cap
  as I/O errors. The playbook stages an initramfs step that shrinks root to the limit minus 1 GiB
  (57.6 GB, `df` 56G), deletes the installer's swap partition after it and discards the freed space;
  `build.sh` restarts the VM once to run it, then the playbook removes the step. It refuses
  when anything but swap follows root.
- **No GNOME** (tag `trim`). Every package not in Amp's list, ours (Docker, git, rsync, acl), a short
  list the VM needs to boot and run VMPal Tools (`apt_keep_system`), a few Recommends hosted orbs also
  have (`apt_keep_like_hosted`), or Debian's required and important priorities is marked automatic,
  and autoremove purges the rest without counting Recommends or Suggests: 1124 packages become 819
  (hosted: 819). GNOME's folders and settings go from user's home. The Desktop is Amp's own labwc
  stack and doesn't use any of it.
- **`/tmp` on the root disk** (`tmp.mount` masked), **no LLMNR or mDNS** in systemd-resolved, and **no
  apt-daily timers**, which took apt's lock while the agent installed packages.
- **`/opt/git/bin` exists.** Amp puts the image's `/opt/git/bin` on the agent's PATH and links
  `/usr/local/bin/git` to it at orb start. The golden links `/opt/git/bin/git` and `/opt/imagemagick/bin/magick`
  to Debian's git and magick.

## Files

| File | Runs on | What it does |
|---|---|---|
| `fetch-upstream.py` | Mac | Reads the orb image from its registry anonymously and saves Amp's pieces into `upstream/`. `--check` reports whether they changed. |
| `upstream/` | (data) | What the last fetch saved (below). Regenerate it; don't edit it. |
| `ansible/golden.yml` | in the VM | The recipe. Runs as root with `-c local`. Can be run again. |
| `ansible/files/shrink-root-*` | in the VM | The initramfs hook and script that shrink root at one boot (tag `disk`). |
| `ansible/files/net/` | in the VM | gvforwarder's unit, tap0's DHCP and the wait-online drop-in (tag `net`, [network.md](network.md)). |
| `ansible/files/seal-identity` | in the VM | Installed as `/usr/local/sbin/seal-identity`: removes credentials and machine identity before a clone. |
| `build.sh` | Mac | Creates or starts the VM with VMPal's network on, copies the recipe and `netproxy/bin/gvforwarder` in, installs `ansible-core`, runs the playbook, restarts the VM once for the root shrink, removes Ansible, seals, shuts down, and switches VMPal's network off with the vsock forward to vmpal-netproxy. |

## Where the definition comes from

Amp doesn't publish the image's Dockerfile: its labels point to the private `github.com/ampcode/amp`
(`orb/Dockerfile`). The image still holds almost all of it:

- **`upstream/history.txt`**: all 55 build steps, in order. The playbook's comments cite them as "img N".
- **`upstream/install-tools.sh`**: Amp's tool installer, recovered **verbatim** from its own `COPY` layer
  (a later step deletes it, but layers keep it). It pins, with SHA-256s:
  - Node 26.13.1, websocat 1.14.1, ripgrep 14.1.0, gh 2.99.0, bun 1.4.4, uv 0.12.9;
  - Nix 2.35.3, which it runs a second time as `user`.

  The playbook runs it unchanged.
- **`upstream/rootfs/`**: the 102 kB `COPY ./rootfs /` layer:
  - the `amp-*` systemd units and slices, `websocat.service`, the ssh drop-in, `daemon.json`, the sudoers rule;
  - the helpers `amp-headless-update-binary`, `amp-headless-apply-env`, `amp-run-workload`,
    `amp-validate-workload-cgroups`, `tmux-sync-env`;
  - `user`'s `.bashrc`, `.tmux.conf`, `.agent-browser/config.json` and `.config/amp/AGENTS.md`.
- **`upstream/amp-wayland.tar.gz`**: the `/opt/amp-wayland` layer (labwc, waymote) for the Desktop. It is
  built elsewhere in Amp's build and is the only binary taken from the image.
- **`upstream/amp-arm64-smoke-test`**: Amp's own check of what an orb must have. Our acceptance test.
- **`upstream/recipe.json`**: parsed from the history:
  - the apt packages (115);
  - the npm globals at their pins (`yarn@1.22.19`, `pnpm@12.0.0`, `agent-browser@0.38.1`);
  - the build arguments and the Python version (3.11.6).
- **`upstream/MANIFEST.json`**: the image digest and labels, and each layer taken: its digest, and a
  hash of what it holds that leaves out timestamps (`contents`).

## Every image step, and what the golden does with it

| Image steps | In Amp's image | In the golden |
|---|---|---|
| 1-5, 8 | Debian 12 buildpack-deps: compilers and dev libraries | **Same package list**, resolved to Debian 13 names (`t64` renames found automatically; `libncurses5-dev` → `libncurses-dev`) |
| 9-17, 20 | Python 3.11.6 built from source into `/usr/local`, pip upgraded | `python_from: uv`: the **same version** from uv (python-build-standalone) in `/opt/python`, linked into `/usr/local/bin`, with no PEP 668 marker so `pip install` works as in the image. `python_from: debian` uses Debian's 3.13 instead |
| 19 | Debian `gh`, then purged by `install-tools.sh` | Skipped; `install-tools.sh` installs the pinned `gh` |
| 21 | Two Mozilla CA roots distrusted | Same |
| 22-27 | Node 20.9 (replaced by `install-tools.sh`'s 26.13.1), the `nodejs` link, yarn 1.22.19 | The `nodejs` link and yarn at the image's pin; Node from `install-tools.sh` |
| 31 | The big apt layer: ssh, tmux, ffmpeg, chromium, the Desktop's libraries and so on | Same list, Debian 13 versions. `git lfs uninstall --system`, ssh on |
| 32-33 | `install-tools.sh`, then `pnpm` and `agent-browser` | **Verbatim**, same pins |
| 34 | Docker CE from Docker's repo, daemon off | Same repo, plus the buildx and compose plugins. `docker_start: on` (default, as verified in our first golden VM); `socket` starts it on first use; `off` matches Amp. Socket `0666` for `amp-run-workload` |
| 35, 37 | `/opt/git` (2.55) and `/opt/imagemagick` (7.1.2) from build stages | git from **trixie-backports** (2.53 today) and **Debian's** ImageMagick 7.1.1, which has `magick`, webp, tiff and heic |
| 36 | `/opt/amp-wayland` | **From the image**, by layer |
| 38-39, 47 | `PATH`, `LD_LIBRARY_PATH`, `NODE_OPTIONS=--use-system-ca` | `/etc/environment` and `/etc/profile.d`, minus the `/opt/git` and `/opt/imagemagick` entries (Amp adds `/opt/git/bin` itself; it links to Debian's git) |
| 40 | `user`, passwordless sudo, groups sudo and docker | Same, on the account VMPal made |
| 42-45 | `~/.amp/bin`, Nix for `user` | Same, by `install-tools.sh nix` |
| 48-49 | rootfs layer, Chromium path for agent-browser, units enabled | **Verbatim**, the same `jq` edit, `amp-headless-env.path` and websocat on |
| 50-51 | The `amp` binary built in Amp's CI, links, `prepared-headless-release` | `amp` from `ampcode.com/install.sh` (it updates itself at each orb start anyway), the same links and marker |
| 52-53 | Smoke test | Run at the end, unchanged except that its browser check is left out (no Chromium until the Desktop starts) |
| (none) | | **Ours:** `multi-user.target`, empty env files, `amp-headless-bootstrap` left off (`dispatch.sh` starts it), `seal-identity`, the network over vsock (tag `net`); VMPal OS's desktop packages purged, root shrunk to the disk limit, `/tmp` on disk, no LLMNR, no apt-daily timers |

## Build

```sh
golden/fetch-upstream.py                       # refresh golden/upstream/ (about 6 MB)
golden/build.sh orb-golden-<date> --create     # new VM: 64 GB disk limit, 4 CPUs, 8 GB
```

A full build takes about 13 minutes: 6 to install VMPal OS, 6 for the playbook, and one restart of
about 20 s for the root shrink.

vmpal-netproxy must be running (`launchd/install.sh`) for a VM built this way to reach anything.

## Test a golden on real threads

Check it in a real orb before the provider uses it:

1. Clone it by hand and spawn into it:
   an orb's VM is named `amp-` plus its thread's ID without `T-`, and `dispatch.sh` starts a VM that
   already exists instead of cloning the golden. So `vmpal clone <new golden> --name amp-<id>`, then a
   message to that (unarchived) thread runs it on the new golden while every other thread keeps the
   current one.
2. Run one thread covering: a command, Docker, `.agents/setup`, a portal, the Desktop with the agent
   driving Chrome, and Terminal.
3. In that running orb, run `sudo amp-validate-workload-cgroups` (expect only its `envd.service` check, for
   E2B's daemon, to fail; `sed '78,85d'` the script to skip it). It checks the `amp-control` and
   `amp-workload` slices on Debian 13's systemd, which only works with Amp's services running.

## Staying up to date

```sh
./fetch-upstream.py --check     # exit 0: unchanged; 10: Amp changed its orb runtime
```

`--check` compares what the golden depends on: the four layers (install-tools, rootfs, amp-wayland, smoke-test),
and every build step and `ENV` of the image except the base image's own files, so any change to Amp's
Dockerfile counts. A layer counts as changed only when what it holds changes: each file's name, size,
permissions, owner and SHA-256. Amp's build stamps new file times into a layer it rebuilds, which
gives it a new digest with the same files, as the smoke-test layer had on 2026-12-10. When a digest
changes, `--check` downloads the layer (and, for a manifest without `contents`, the saved one too). It ignores the image digest, which changes with every Amp release because the image
carries the `amp` binary: during the day this was written the digest changed three times while all of
these stayed the same. A daily job:

1. `--check` exits 10;
2. `./fetch-upstream.py`;
3. `golden/build.sh orb-golden-<date> --create`;
4. the real-orb check;
5. set `DEFAULT_GOLDEN` in `provider/run.sh`, restart the provider, and keep the previous golden VM
   until the new one has served real threads.

## Known gaps and risks

- **Where the golden differs from Amp's image.** It runs `install-tools.sh` unchanged, so Node, bun,
  rg, gh, uv, websocat and Nix in `/usr/local` are exactly Amp's. It differs in:
  - git from Debian's trixie-backports (2.53 today) instead of Amp's 2.55;
  - ImageMagick 7.1.1 (Debian) instead of 7.1.2;
  - Python 3.11.6 from python-build-standalone instead of Amp's own build (same version);
  - no Debian 12 binaries copied out of the image, except `amp-wayland`.
- **Compared with Amp-hosted orbs**, the golden has Debian 13's ffmpeg, tmux, Chromium and libraries
  where Amp has Debian 12's. A project's `.agents/setup` that pins a Debian 12 package version would
  notice.
- **`install-tools.sh` is run as it comes.** If Amp changes it in a way that depends on a step the golden
  replaces, it fails loudly: it checks every version it installs.
- **The root shrink assumes VMPal OS's layout** (EFI, root, then swap at the end of the disk). It stops
  with an error if anything but swap follows root, and skips itself at boot unless the root file
  system's UUID matches. The initramfs logs to `/run/initramfs/amp-orb-shrink-root.log`.
- **The trim keeps only what the recipe names.** A package a project's `.agents/setup` expects from
  VMPal OS's desktop install (none of Amp's image has) would be missing; `apt-get install` brings it back.
- **The rootfs layer is Amp's internals.** A new unit or helper may need a package the golden doesn't install.
  `--check` flags the change; the smoke test and the real-orb check are what show whether it matters.
