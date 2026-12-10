// vmpal-netproxy: the network of one VMPal VM whose own network is off, reached over vsock.
//
// The VM runs gvforwarder (gvisor-tap-vsock), which turns a tap device into Ethernet frames on
// vsock port 1024; VMPal relays that port to this program's Unix socket
// (vmpal set <vm> --network off --vsock-forward 1024:<socket>:to-mac). This program is the other end:
// a gVisor network stack that hands out 192.168.127.2 by DHCP and makes the guest's TCP and UDP
// connections from this Mac, but only to public internet addresses. The Mac itself, the LAN, Tailscale
// (100.64.0.0/10) and every other private or special range are refused. DNS to the gateway goes to a
// public resolver, never the Mac's own (which would answer tailnet and LAN names).
//
//	vmpal-netproxy -socket /tmp/vmpal-gv/gv.sock [-dns 8.8.8.8:53] [-log-allowed]
package main

import (
	"context"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/services/dhcp"
	"github.com/containers/gvisor-tap-vsock/pkg/services/forwarder"
	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

const (
	subnet     = "192.168.127.0/24"
	gatewayIP  = "192.168.127.1"
	gatewayMAC = "5a:94:ef:e4:0c:dd"
	guestIP    = "192.168.127.2"
	guestMAC   = "5a:94:ef:e4:0c:ee" // gvforwarder's default
	mtu        = 1500
)

// Never reachable from the guest: everything that isn't a public unicast IPv4 address.
var blocked = prefixes(
	"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
	"192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
	"203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
)

var (
	dnsUpstream = flag.String("dns", "8.8.8.8:53", "resolver the guest's DNS (to the gateway) goes to")
	logAllowed  = flag.Bool("log-allowed", false, "log every connection, not only refused ones")
	gateway     = tcpip.AddrFrom4Slice(net.ParseIP(gatewayIP).To4())
)

func prefixes(s ...string) []netip.Prefix {
	out := make([]netip.Prefix, len(s))
	for i, p := range s {
		out[i] = netip.MustParsePrefix(p)
	}
	return out
}

// allowed: a public IPv4 address that isn't one of this Mac's own (a Mac with a public address).
func allowed(ip netip.Addr) bool {
	if !ip.Is4() {
		return false
	}
	for _, p := range blocked {
		if p.Contains(ip) {
			return false
		}
	}
	addrs, _ := net.InterfaceAddrs()
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok {
			if own, ok := netip.AddrFromSlice(n.IP); ok && own.Unmap() == ip {
				return false
			}
		}
	}
	return true
}

// target is where a guest connection to addr:port really goes, or false when it is refused.
func target(proto string, addr tcpip.Address, port uint16) (string, bool) {
	if addr == gateway && port == 53 {
		return *dnsUpstream, true
	}
	ip, _ := netip.AddrFromSlice(addr.AsSlice())
	dst := net.JoinHostPort(ip.String(), strconv.Itoa(int(port)))
	if !allowed(ip) {
		log.Printf("refused %s %s", proto, dst)
		return "", false
	}
	if *logAllowed {
		log.Printf("allowed %s %s", proto, dst)
	}
	return dst, true
}

func pipe(a, b net.Conn) {
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		_, _ = io.Copy(dst, src)
		if c, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = c.CloseWrite()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	<-done
	a.Close()
	b.Close()
}

// idleUDP closes a UDP session after forwarder.UDPConnTrackTimeout without traffic.
type idleUDP struct{ c *gonet.UDPConn }

func (u idleUDP) ReadFrom(b []byte) (int, net.Addr, error) {
	_ = u.c.SetReadDeadline(time.Now().Add(forwarder.UDPConnTrackTimeout))
	return u.c.ReadFrom(b)
}
func (u idleUDP) WriteTo(b []byte, a net.Addr) (int, error) {
	_ = u.c.SetReadDeadline(time.Now().Add(forwarder.UDPConnTrackTimeout))
	return u.c.WriteTo(b, a)
}
func (u idleUDP) SetReadDeadline(t time.Time) error { return u.c.SetReadDeadline(t) }
func (u idleUDP) Close() error                      { return u.c.Close() }

func newStack(link stack.LinkEndpoint) *stack.Stack {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
	})
	if err := s.CreateNIC(1, link); err != nil {
		log.Fatal(err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: gateway.WithPrefix(),
	}, stack.AddressProperties{}); err != nil {
		log.Fatal(err)
	}
	// Spoofing and promiscuous: the stack answers for every destination, so the forwarders below see
	// every connection the guest opens.
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)
	_, n, _ := net.ParseCIDR(subnet)
	sub, _ := tcpip.NewSubnet(tcpip.AddrFromSlice(n.IP), tcpip.MaskFromBytes(n.Mask))
	s.SetRouteTable([]tcpip.Route{{Destination: sub, NIC: 1}})

	tcpFwd := tcp.NewForwarder(s, 0, 128, func(r *tcp.ForwarderRequest) {
		id := r.ID()
		dst, ok := target("tcp", id.LocalAddress, id.LocalPort)
		if !ok {
			r.Complete(true) // RST: refused at once, not a timeout
			return
		}
		out, err := net.DialTimeout("tcp", dst, 30*time.Second)
		if err != nil {
			r.Complete(true)
			return
		}
		var wq waiter.Queue
		ep, terr := r.CreateEndpoint(&wq)
		r.Complete(false)
		if terr != nil {
			out.Close()
			return
		}
		pipe(gonet.NewTCPConn(&wq, ep), out)
	})
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcpFwd.HandlePacket)

	udpFwd := udp.NewForwarder(s, func(r *udp.ForwarderRequest) bool {
		id := r.ID()
		if id.LocalAddress == header.IPv4Broadcast {
			return true
		}
		dst, ok := target("udp", id.LocalAddress, id.LocalPort)
		if !ok {
			return true // dropped
		}
		var wq waiter.Queue
		ep, err := r.CreateEndpoint(&wq)
		if err != nil {
			return false
		}
		p, _ := forwarder.NewUDPProxy(idleUDP{gonet.NewUDPConn(&wq, ep)}, func(net.Addr) (net.Conn, error) {
			return net.Dial("udp", dst)
		})
		go func() { p.Run(); ep.Close() }()
		return true
	})
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udpFwd.HandlePacket)
	// No ICMP handler: ping leaves the guest nowhere.
	return s
}

func main() {
	sock := flag.String("socket", "", "Unix socket VMPal's vsock forward connects to")
	flag.Parse()
	if *sock == "" {
		log.Fatal("-socket is required")
	}

	link, err := tap.NewLinkEndpoint(false, mtu, gatewayMAC, gatewayIP, nil)
	if err != nil {
		log.Fatal(err)
	}
	sw := tap.NewSwitch(false)
	link.Connect(sw)
	sw.Connect(link)
	s := newStack(link)

	pool, err := tap.NewIPPool(subnet)
	if err != nil {
		log.Fatal(err)
	}
	_ = pool.Reserve(gatewayIP, gatewayMAC)
	_ = pool.Reserve(guestIP, guestMAC)
	d, err := dhcp.New(&types.Configuration{Subnet: subnet, GatewayIP: gatewayIP, MTU: mtu}, s, pool)
	if err != nil {
		log.Fatal(err)
	}
	go func() { log.Fatal(d.Serve()) }()

	_ = os.Remove(*sock)
	ln, err := net.Listen("unix", *sock)
	if err != nil {
		log.Fatal(err)
	}
	if err := os.Chmod(*sock, 0o600); err != nil {
		log.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc(types.ConnectPath, func(w http.ResponseWriter, _ *http.Request) {
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		_ = rw.Flush()
		log.Printf("guest connected")
		err = sw.Accept(context.Background(), conn, types.HyperKitProtocol)
		log.Printf("guest disconnected: %v", err)
	})
	log.Printf("listening on %s; DNS to %s", *sock, *dnsUpstream)
	log.Fatal(http.Serve(ln, mux))
}
