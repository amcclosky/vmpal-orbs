# Mac network limits for Linux orbs

`morbs-netproxy` forwards TCP and UDP traffic to public IPv4 addresses. The [macOS runner](mac-runner.md#limits) uses VMPal's shared network instead.

## Destinations

The [destination filter](../netproxy/filter.go) blocks the Mac's own addresses, private networks, Tailscale, and cloud metadata. Each orb has a separate gVisor network stack. Orbs cannot reach each other through the virtual network.

The proxy resets refused TCP connections. IPv6 and ICMP are unavailable, so `ping` fails even when HTTPS works.

## Host socket

The sealed golden VM disables VMPal networking. VMPal forwards vsock port `1024` to `~/.local/state/morbs/net.sock` on the Mac. The socket has mode `600`. Its parent directory has mode `700`.

The guest sends Ethernet frames through `gvforwarder` on `tap0`. The [guest network files](../golden/ansible/files/net) preserve the MAC address across reconnects. `systemd-networkd` waits for DHCP on `tap0` and leaves Docker bridges to Docker.

| Setting | Default |
| --- | --- |
| Guest address | `192.168.127.2` |
| Gateway | `192.168.127.1` |
| DNS upstream | `8.8.8.8` |
| Maximum transmission unit | 1,500 bytes |
| TCP connections and UDP flows | 512 per orb, 2,048 across the proxy |
| TCP buffer | 256 KiB per direction per flow |
| Refusal log | 20 entries per orb per minute, then a summary |

A disconnect closes the guest's network stack and its host sockets. `gvforwarder` reconnects after a [proxy restart](mac-provider.md#update-the-network-proxy). The [connection checks](mac-provider.md#diagnose-a-disconnected-orb) cover both the host and guest.

## Host files and devices

The golden VM disables shared folders, clipboard access, drag and drop, and the GPU. VMPal agent control stays on for provider commands. Each VM has a writable folder on the Mac at guest path `/media/VMPal/Agent`. VMPal limits that folder to 1 GB.
