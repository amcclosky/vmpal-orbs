# Mac Linux orb networking

The [Mac provider](mac-provider.md) allows outbound TCP and UDP to public IPv4 addresses. Orbs cannot directly reach the host Mac, private LAN addresses, Tailscale, cloud metadata or other orbs. IPv6 and ICMP are unavailable, so use an HTTPS request instead of `ping` to check connectivity. The [macOS runner](mac-runner.md#limits) uses a different network.

## Traffic path

The golden disables VMPal networking and forwards vsock port 1024 to `~/.local/state/morbs/net.sock`. In the guest, `gvforwarder` sends frames from `tap0` over that connection. The [guest configuration](../golden/ansible/files/net) pins the interface's MAC address across reconnects, waits for DHCP on `tap0` and leaves Docker bridges to Docker.

On the host, `morbs-netproxy` gives each connection its own gVisor network stack. Each guest gets `192.168.127.2` and gateway `192.168.127.1`. The gateway forwards DNS to `8.8.8.8` by default. The [filter](../netproxy/filter.go) checks destination IPs, including the Mac's own addresses, before the Mac opens a connection. Refused TCP connections reset immediately.

The default limits are 512 flows per orb, 2,048 total, 256 KiB of TCP buffering per direction per flow and a 1,500-byte MTU. The proxy logs up to 20 refusals per minute per orb, then summarizes them. Disconnecting closes the stack and its host sockets.

The golden disables shared folders, clipboard, drag and drop and GPU access. VMPal agent control remains enabled for provider commands. Each VM has a writable, host-backed Agent folder at `/media/VMPal/Agent`, capped at 1 GB.

## Diagnose a disconnected orb

1. On the Mac, run `provider/status.sh`. Check `~/Library/Logs/morbs/netproxy.log` for connections and refusals. The socket should have mode `600` in a `700` directory. The VM's vsock target must resolve to that socket. Keep any required directory symlink while clones or snapshots still reference it.
2. In the orb, check `journalctl -u gvforwarder -u systemd-networkd`. If `tap0` lacks an address after reconnecting, run `sudo systemctl restart gvforwarder`. Check `10-tap0.link` in the golden if the issue recurs.
3. Run `bash tools/orb-check.sh` in an orb with the repo checked out. A VM with VMPal shared networking enabled does not have the proxy's isolation. Use a sealed [golden](golden.md) for new clones.

## Update the proxy

Run `netproxy/build.sh` to test the filter and build both binaries. For a first install, run `launchd/install.sh netproxy`. After a host binary update, an unchanged plist won't trigger a restart. When a brief interruption to **all orbs on this Mac** is acceptable, run:

```sh
launchctl kickstart -k "gui/$(id -u)/com.amcclosky.morbs.netproxy"
```

Guests reconnect automatically. To deploy a changed `gvforwarder`, rebuild the golden as well.
