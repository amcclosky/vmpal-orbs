# Amp-hosted and Mac Linux orbs

Amp's `a1.small` and `a1.medium` match the [Mac provider's `small` and `medium`](provider-reference.md#orb-sizes) in CPU count and memory. They differ in CPU architecture and package sources.

| Resource | Amp-hosted Linux orb | Mac Linux orb |
| --- | --- | --- |
| CPU and VM | x86_64 on Firecracker | arm64 on VMPal |
| Python | System Python | Python from `uv` |
| Git and ImageMagick | Amp template builds | Debian packages |
| Docker | The CLI alone does not indicate a running daemon. | The VM includes Engine, Buildx, and Compose. The daemon starts on demand with `sudo systemctl start docker`. |
| Desktop | Chrome on x86_64 | `amp orb desktop ensure` installs Chromium on first use. The build smoke test skips the browser check. |
| Disk | About 60 GB | 64 GB limit, about 56 GiB usable |
| Network | Hosted network and E2B services | [Public IPv4 through netproxy](network.md), no `envd.service` |

## Memory limits

Both configurations store `/tmp` on disk and enforce a hard memory limit without swap. The Mac golden VM sets `MemoryHigh=infinity`. A command that exhausts memory reaches `MemoryMax`, where the kernel can stop the command instead of throttling it indefinitely. `sudo amp-validate-workload-cgroups` can flag both `MemoryHigh` and the missing `envd.service`.

## Inventory commands

The [inventory script](../tools/orb-inventory.sh) runs in the agent shell of either orb. Its output reflects the current thread's environment.

| Command | Output or effect |
| --- | --- |
| `bash tools/orb-inventory.sh sys` | Operating system, CPU, memory, and limits |
| `bash tools/orb-inventory.sh svc` | Services |
| `bash tools/orb-inventory.sh pkgs` | Installed packages |
| `bash tools/orb-inventory.sh env` | Environment variables. Output can contain private values. |
| `bash tools/orb-inventory.sh mem` | **Exhausts memory.** Suitable only for a disposable thread. |
| `bash tools/orb-inventory.sh after` | Memory events and kernel logs after the memory test |
