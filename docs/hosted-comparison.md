# Amp-hosted and Mac Linux orbs

Match CPU and memory first: compare `a1.small` with `small` or `a1.medium` with `medium`. The [Mac provider](mac-provider.md) uses a different architecture and package source, so identical sizes do not guarantee identical builds.

| Check | Amp-hosted Linux orb | Mac Linux orb |
| --- | --- | --- |
| CPU and VM | x86_64, Firecracker | arm64, VMPal |
| Tools | Hosted template, system Python | [Golden recipe](golden.md), Python via uv, Debian Git and ImageMagick |
| Docker | Check daemon availability separately from the CLI | Engine, Buildx and Compose installed. Start with `sudo systemctl start docker` |
| Desktop | Chrome on x86_64 | `amp orb desktop ensure` installs Chromium on first use. The build smoke test skips the browser check |
| Storage | About 60 GB, disk-backed `/tmp` | 64 GB cap, about 56 GiB usable, disk-backed `/tmp` |
| Networking | Hosted network and E2B services | [Public IPv4 through netproxy](network.md), no `envd.service` |

## Memory limits

Both configurations use a hard workload limit without swap. The Mac golden sets `MemoryHigh=infinity` so a command that exhausts memory reaches `MemoryMax` and the kernel can kill it instead of throttling it indefinitely. Amp's cgroup validator can flag this setting and the missing E2B daemon.

## Compare a project

Run the same [inventory script](../tools/orb-inventory.sh) through the agent shell in both orbs. Start with `bash tools/orb-inventory.sh sys`. Use `svc` for services and `pkgs` for installed packages. Review `env` locally and redact private values before sharing. Reserve `mem` for disposable threads: it deliberately exhausts memory. Use `after` to inspect the result.
