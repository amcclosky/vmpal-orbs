package main

import (
	"net"
	"net/netip"
	"sync"
	"time"
)

// blocked is every IPv4 range an orb must not reach: this Mac, its LAN, Tailscale, link-local
// (cloud metadata), multicast and the reserved blocks. Only public unicast IPv4 is left.
var blocked = mustPrefixes(
	"0.0.0.0/8",       // "this network"
	"10.0.0.0/8",      // private
	"100.64.0.0/10",   // carrier-grade NAT, Tailscale
	"127.0.0.0/8",     // loopback
	"169.254.0.0/16",  // link-local, cloud metadata
	"172.16.0.0/12",   // private
	"192.0.0.0/24",    // IETF protocol assignments
	"192.0.2.0/24",    // documentation
	"192.168.0.0/16",  // private: the LAN, VMPal's 192.168.64/128 networks, this proxy's subnet
	"198.18.0.0/15",   // benchmarking
	"198.51.100.0/24", // documentation
	"203.0.113.0/24",  // documentation
	"224.0.0.0/4",     // multicast
	"240.0.0.0/4",     // reserved and broadcast
)

func mustPrefixes(s ...string) []netip.Prefix {
	out := make([]netip.Prefix, len(s))
	for i, p := range s {
		out[i] = netip.MustParsePrefix(p)
	}
	return out
}

// allowed reports whether an orb may connect to ip: a public IPv4 address that isn't one of
// own, this Mac's addresses (a Mac with a public address would otherwise be reachable).
func allowed(ip netip.Addr, own []netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.Is4() {
		return false
	}
	for _, p := range blocked {
		if p.Contains(ip) {
			return false
		}
	}
	for _, a := range own {
		if a.Unmap() == ip {
			return false
		}
	}
	return true
}

var hostCache struct {
	sync.Mutex
	at    time.Time
	addrs []netip.Addr
}

// hostAddrs lists this Mac's interface addresses, read again every 5 s because they change as the
// Mac moves between networks.
func hostAddrs() []netip.Addr {
	hostCache.Lock()
	defer hostCache.Unlock()
	if time.Since(hostCache.at) > 5*time.Second {
		hostCache.addrs, hostCache.at = readHostAddrs(), time.Now()
	}
	return hostCache.addrs
}

func readHostAddrs() []netip.Addr {
	addrs, _ := net.InterfaceAddrs()
	out := make([]netip.Addr, 0, len(addrs))
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok {
			if ip, ok := netip.AddrFromSlice(n.IP); ok {
				out = append(out, ip.Unmap())
			}
		}
	}
	return out
}
