package main

import (
	"net/netip"
	"testing"
)

func TestAllowed(t *testing.T) {
	own := []netip.Addr{netip.MustParseAddr("203.0.114.7")} // this Mac with a public address
	cases := []struct {
		ip   string
		want bool
	}{
		{"34.54.147.251", true}, // ampcode.com
		{"8.8.8.8", true},
		{"1.1.1.1", true},
		{"100.63.255.255", true}, // just below Tailscale's range
		{"100.128.0.0", true},    // just above it
		{"172.15.255.255", true}, // just below 172.16/12
		{"172.32.0.0", true},     // just above it
		{"192.167.255.255", true},
		{"192.169.0.0", true},

		{"203.0.114.7", false},   // the Mac's own public address
		{"192.168.2.1", false},   // LAN router
		{"192.168.64.1", false},  // VMPal's shared network
		{"192.168.127.1", false}, // this proxy's gateway
		{"10.0.0.1", false},
		{"172.16.0.1", false},
		{"172.31.255.255", false},
		{"100.64.0.1", false},
		{"100.100.100.100", false}, // Tailscale DNS
		{"100.127.255.255", false},
		{"169.254.169.254", false}, // cloud metadata
		{"127.0.0.1", false},
		{"0.0.0.0", false},
		{"224.0.0.251", false}, // mDNS
		{"255.255.255.255", false},
		{"::ffff:192.168.2.1", false}, // IPv4-mapped LAN address
		{"::ffff:8.8.8.8", true},
		{"2606:4700::1111", false}, // no IPv6 at all
	}
	for _, c := range cases {
		if got := allowed(netip.MustParseAddr(c.ip), own); got != c.want {
			t.Errorf("allowed(%s) = %v, want %v", c.ip, got, c.want)
		}
	}
}
