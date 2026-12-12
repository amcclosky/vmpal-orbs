# The Mac orbs' network: `morbs-netproxy`

Mac orbs in morbs reach public internet addresses and nothing else. They can't reach the host Mac, its LAN, Tailscale,
cloud metadata, or each other. An orb VM has VMPal's network card switched off, and all of its traffic
goes over vsock to `morbs-netproxy`, a Go program on the host Mac that decides what each connection may
reach.

## Why not VMPal's network with a firewall

VMPal's shared NAT lets a full VM reach the host Mac (`192.168.64.1`, where Screen Sharing and rapportd
answer) and the LAN router. Orbs run agent code with passwordless sudo, so a firewall inside the VM
is no boundary. VMPal has no internet-only mode for full VMs, and `pf` rules on the host Mac were rejected
because they change the Mac's firewall for everything. Agent OS VMs are internet-only, but their NAT
is built into VMPal's per-VM process and isn't available to full VMs, and Agent OS runs no systemd or
Docker.

VMPal does offer `--network off` and `--vsock-forward <port>:<socket>:to-mac`, which joins a guest
vsock port to a Unix socket on the host Mac. `morbs-netproxy` is built on those two.

## How a packet leaves an orb

```
orb VM (network off)                        host Mac
  app → tap0 (192.168.127.2)
      → gvforwarder ── vsock port 1024 ──→  VMPal ──→ ~/.local/state/morbs/net.sock
                                                         → morbs-netproxy: this orb's own gVisor stack
                                                           → filter → dial from the Mac → internet
```

- **In the guest** (recipe tag `net`, `golden/ansible/files/net/`): `gvforwarder` from
  gvisor-tap-vsock v0.9.1 moves tap0's Ethernet frames to vsock port 1024 and redials every second if
  the proxy restarts or the VM resumes. Its tap library deletes tap0 when the connection drops and each
  redial makes a new one, which the kernel would give a random MAC address that netproxy drops;
  `10-tap0.link` gives every new tap0 netproxy's `guestMAC`. systemd-networkd runs DHCP on tap0. A drop-in makes `systemd-networkd-wait-online`
  wait for tap0 only: VMPal leaves its own card with no carrier, and waiting for it stalled Amp's
  bootstrap for 2 minutes. `10-containers.network` leaves Docker's veths and bridges to Docker:
  VMPal Tools' `20-vmpal.network` matches every Ethernet link and ran DHCP on them, so containers on
  Docker's default bridge had no network, on VMPal's network too.
- **The VM's settings**: `golden/build.sh` seals the golden with `--network off --vsock-forward
  1024:<socket>:to-mac`. Clones keep both, so every orb and project snapshot has them.
- **On the Mac** (`netproxy/`): each connection is one VM and gets its own gVisor network stack with
  a DHCP server (gateway 192.168.127.1, guest 192.168.127.2). Every orb has the same addresses in its
  own copy, so orbs can't see each other. The stack accepts every TCP connection and UDP flow the
  guest opens, checks the destination, and dials it from the Mac.

## What an orb may reach

`netproxy/filter.go` allows public unicast IPv4 only. Refused:

| Range | Why |
|---|---|
| 10/8, 172.16/12, 192.168/16 | Private: the LAN, VMPal's 192.168.64 and 192.168.128 networks, the proxy's own subnet |
| 100.64/10 | Carrier-grade NAT, including Tailscale and 100.100.100.100 |
| 127/8, 0/8 | Loopback, "this network" |
| 169.254/16 | Link-local, cloud metadata |
| 224/4, 240/4 | Multicast, reserved, broadcast |
| 192.0.0/24, 192.0.2/24, 198.18/15, 198.51.100/24, 203.0.113/24 | Reserved and documentation |
| The host Mac's own addresses | A Mac with a public address would otherwise be reachable (re-read every 5 s) |

DNS sent to the gateway goes to 8.8.8.8 (`-dns`), never to the Mac's resolver, which would answer
tailnet and LAN names. The proxy only dials IP addresses, never names. No IPv6 (the stack has no IPv6)
and no ICMP: `ping` gets no answer. A refused TCP connection gets a reset at once, not a timeout.

Besides the network, an orb shares nothing with the host Mac: `golden/build.sh` turns off shared folders,
clipboard, drag and drop, and the GPU. VMPal's agent control stays on, since `dispatch.sh` runs its
commands through it, and with it comes VMPal's Agent folder (`/media/VMPal/Agent`): a notes folder for
that VM alone, on the Mac, writable and capped at 1 GB.

## Limits a hostile guest can't pass

| Limit | Default | Why |
|---|---|---|
| Open TCP connections and UDP flows per orb | 512 (`-max-flows`) | One orb can't take every socket |
| The same, all orbs together | 2048 (`-max-flows-total`) | The proxy's own file descriptors (limit 65,536) |
| TCP buffers per flow | 256 KiB each way | gVisor's 1 MiB default let one orb pin about 2 GiB |
| Frames | From the guest's MAC to the gateway or broadcast, at most MTU 1500 | Upstream's switch learned every spoofed source MAC, without limit |
| Refusal log lines | 20 a minute per orb, then a count | A scan can't fill the log; gvisor-tap-vsock's own logging is off |
| On disconnect | The orb's stack is destroyed and its host sockets closed | A server that never closes can't hold sockets after the orb has gone |

An independent review found the last four problems; all are fixed.

## Operate

- launchd agent `com.amcclosky.morbs.netproxy` (`launchd/netproxy.plist`, installed by
  `launchd/install.sh`), socket mode 0600 in a 0700 folder.
- VMs made before the project was renamed, `orb-golden-20261210b` and its clones and snapshots among
  them, forward to `~/.local/state/vmpal-orbs/net.sock`. Keep `~/.local/state/vmpal-orbs` as a symlink to
  `~/.local/state/morbs` until the last of them is gone.
- Log `~/Library/Logs/morbs/netproxy.log`: one line per orb connect and disconnect, named by
  VM (`amp-01a25e54-…#3: connected`), and refused connections. `-log-allowed` logs every connection.
- `netproxy/build.sh` runs the filter's tests and builds both ends. After a rebuild, `launchd/install.sh
  netproxy` doesn't restart an unchanged plist: use `launchctl kickstart -k
  gui/$(id -u)/com.amcclosky.morbs.netproxy`. Orbs lose their connections for a few seconds and
  gvforwarder redials. Orbs cloned from a golden before `orb-golden-20261210b` lack `10-tap0.link` and
  stay offline until `systemctl restart gvforwarder` (a spawn does it), so restart netproxy only while
  none of them runs.
- A VM made before the netproxy (VMPal's network on) still has VMPal's NAT. Move it with `vmpal set <vm>
  --network off --vsock-forward 1024:$HOME/.local/state/morbs/net.sock:to-mac` and the guest files
  from tag `net`.
