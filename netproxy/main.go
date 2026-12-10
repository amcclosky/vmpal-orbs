// vmpal-netproxy is the only network of vmpal-mini's orbs.
//
// An orb VM has VMPal's network off. Inside it, gvforwarder (gvisor-tap-vsock) turns the tap0
// device into Ethernet frames on vsock port 1024, and VMPal relays that port to this program's
// Unix socket (the golden VM's --vsock-forward 1024:<socket>:to-mac, which clones keep).
//
// Each connection is one VM, and gets its own gVisor network stack: DHCP gives it 192.168.127.2,
// and its TCP and UDP connections are made from this Mac, but only to public internet addresses
// (filter.go). Orbs can't reach this Mac, the LAN, Tailscale or each other. DNS to the gateway
// goes to a public resolver, never to this Mac's own, which would answer tailnet and LAN names.
//
//	vmpal-netproxy -socket ~/.local/state/vmpal-orbs/net.sock [-dns 8.8.8.8:53] [-log-allowed]
//	               [-max-flows 512] [-max-flows-total 2048]
package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/services/dhcp"
	"github.com/containers/gvisor-tap-vsock/pkg/services/forwarder"
	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"github.com/sirupsen/logrus"
	"golang.org/x/sys/unix"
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

// The same small network inside every orb; each orb has its own copy.
const (
	subnet     = "192.168.127.0/24"
	gatewayIP  = "192.168.127.1"
	gatewayMAC = "5a:94:ef:e4:0c:dd"
	guestIP    = "192.168.127.2"
	guestMAC   = "5a:94:ef:e4:0c:ee" // gvforwarder's default
	mtu        = 1500
)

var (
	dnsUpstream = flag.String("dns", "8.8.8.8:53", "resolver for the orbs' DNS (queries to the gateway)")
	logAllowed  = flag.Bool("log-allowed", false, "log every connection an orb makes, not only refused ones")
	maxFlows    = flag.Int("max-flows", 512, "open TCP connections and UDP sessions per orb")
	maxTotal    = flag.Int("max-flows-total", 2048, "open TCP connections and UDP sessions of all orbs together")
	gateway     = tcpip.AddrFrom4Slice(net.ParseIP(gatewayIP).To4())
	nextID      atomic.Int64
	allFlows    chan struct{} // -max-flows-total
)

// tcpBuffer bounds each TCP flow's send and receive buffers in the orb's stack (gVisor's default is
// 1 MiB each), so a guest holding its flows open pins at most about 2 x 256 KiB x max-flows.
const tcpBuffer = 256 << 10

// orb is one VM's connection and network.
type orb struct {
	name  string // the VMPal VM, such as amp-01a25e54-…, from the process that connected
	flows chan struct{}
	ctx   context.Context // done when the orb disconnects

	mu         sync.Mutex
	logged     int // refusals logged this minute
	suppressed int
	window     time.Time
}

func (o *orb) logf(format string, a ...any) {
	log.Printf("%s: "+format, append([]any{o.name}, a...)...)
}

// refused logs at most 20 refusals a minute per orb, then a count, so a scan can't flood the log.
func (o *orb) refused(proto, dst, why string) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if now := time.Now(); now.Sub(o.window) > time.Minute {
		if o.suppressed > 0 {
			o.logf("refused %d more connections in the last minute", o.suppressed)
		}
		o.window, o.logged, o.suppressed = now, 0, 0
	}
	if o.logged >= 20 {
		o.suppressed++
		return
	}
	o.logged++
	o.logf("refused %s %s (%s)", proto, dst, why)
}

// target is where an orb's connection to addr:port goes, or "" when it's refused.
func (o *orb) target(proto string, addr tcpip.Address, port uint16) string {
	if addr == gateway && port == 53 {
		return *dnsUpstream
	}
	ip, _ := netip.AddrFromSlice(addr.AsSlice())
	dst := net.JoinHostPort(ip.String(), strconv.Itoa(int(port)))
	if !allowed(ip, nil) || !allowed(ip, hostAddrs()) { // the cheap check first: a flood is mostly refusals
		o.refused(proto, dst, "not a public address")
		return ""
	}
	if *logAllowed {
		o.logf("%s %s", proto, dst)
	}
	return dst
}

// takeFlow reserves one of the orb's flows and one of all orbs' flows; false when either is used up.
func (o *orb) takeFlow(proto, dst string) bool {
	select {
	case o.flows <- struct{}{}:
	default:
		o.refused(proto, dst, fmt.Sprintf("%d flows already open", cap(o.flows)))
		return false
	}
	select {
	case allFlows <- struct{}{}:
		return true
	default:
		<-o.flows
		o.refused(proto, dst, fmt.Sprintf("all orbs have %d flows open", cap(allFlows)))
		return false
	}
}

func (o *orb) dropFlow() { <-allFlows; <-o.flows }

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

// idleUDP ends a UDP session after forwarder.UDPConnTrackTimeout without traffic.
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

// network builds the orb's own stack, DHCP server and forwarders on link.
func (o *orb) network(link *tap.LinkEndpoint) (*stack.Stack, error) {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
	})
	sendBuf := tcpip.TCPSendBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}
	recvBuf := tcpip.TCPReceiveBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}
	if err := s.SetTransportProtocolOption(tcp.ProtocolNumber, &sendBuf); err != nil {
		return nil, fmt.Errorf("TCP send buffer: %s", err)
	}
	if err := s.SetTransportProtocolOption(tcp.ProtocolNumber, &recvBuf); err != nil {
		return nil, fmt.Errorf("TCP receive buffer: %s", err)
	}
	if err := s.CreateNIC(1, link); err != nil {
		return nil, fmt.Errorf("NIC: %s", err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: gateway.WithPrefix(),
	}, stack.AddressProperties{}); err != nil {
		return nil, fmt.Errorf("address: %s", err)
	}
	// Spoofing and promiscuous: the stack answers for every destination, so the forwarders below
	// see every connection the orb opens.
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)
	_, n, _ := net.ParseCIDR(subnet)
	sub, _ := tcpip.NewSubnet(tcpip.AddrFromSlice(n.IP), tcpip.MaskFromBytes(n.Mask))
	s.SetRouteTable([]tcpip.Route{{Destination: sub, NIC: 1}})

	tcpFwd := tcp.NewForwarder(s, tcpBuffer, 128, func(r *tcp.ForwarderRequest) {
		id := r.ID()
		dst := o.target("tcp", id.LocalAddress, id.LocalPort)
		if dst == "" || !o.takeFlow("tcp", dst) {
			r.Complete(true) // reset: refused at once, not a timeout
			return
		}
		defer o.dropFlow()
		d := net.Dialer{Timeout: 30 * time.Second}
		out, err := d.DialContext(o.ctx, "tcp", dst)
		if err != nil {
			r.Complete(true)
			return
		}
		// A server that never closes would otherwise keep this socket after the orb has gone.
		defer context.AfterFunc(o.ctx, func() { out.Close() })()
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
		dst := o.target("udp", id.LocalAddress, id.LocalPort)
		if dst == "" || !o.takeFlow("udp", dst) {
			return true // dropped
		}
		var wq waiter.Queue
		ep, err := r.CreateEndpoint(&wq)
		if err != nil {
			o.dropFlow()
			return false
		}
		p, _ := forwarder.NewUDPProxy(idleUDP{gonet.NewUDPConn(&wq, ep)}, func(net.Addr) (net.Conn, error) {
			return net.Dial("udp", dst)
		})
		go func() { p.Run(); ep.Close(); o.dropFlow() }()
		return true
	})
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udpFwd.HandlePacket)
	// No ICMP handler: ping leaves the orb nowhere.

	pool, err := tap.NewIPPool(subnet)
	if err != nil {
		return nil, err
	}
	_ = pool.Reserve(gatewayIP, gatewayMAC)
	_ = pool.Reserve(guestIP, guestMAC)
	d, err := dhcp.New(&types.Configuration{Subnet: subnet, GatewayIP: gatewayIP, MTU: mtu}, s, pool)
	if err != nil {
		return nil, err
	}
	go func() { _ = d.Serve() }()
	return s, nil
}

var vmPath = regexp.MustCompile(`/([^/]+)\.vmpal(\s|$)`)

// peerVM names the VM behind a connection: VMPal runs one process per VM, with the VM's folder
// on its command line. "?" when that can't be read.
func peerVM(c net.Conn) string {
	uc, ok := c.(*net.UnixConn)
	if !ok {
		return "?"
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return "?"
	}
	pid := 0
	_ = raw.Control(func(fd uintptr) { pid, _ = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID) })
	if pid <= 0 {
		return "?"
	}
	args, err := exec.Command("/bin/ps", "-o", "command=", "-p", strconv.Itoa(pid)).Output()
	if m := vmPath.FindSubmatch(args); err == nil && m != nil {
		return string(m[1])
	}
	return "pid " + strconv.Itoa(pid)
}

func serveOrb(conn net.Conn, r *bufio.Reader) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	o := &orb{name: fmt.Sprintf("%s#%d", peerVM(conn), nextID.Add(1)), flows: make(chan struct{}, *maxFlows), ctx: ctx}
	link, err := tap.NewLinkEndpoint(false, mtu, gatewayMAC, gatewayIP, nil)
	if err != nil {
		o.logf("can't make its link: %v", err)
		return
	}
	w, err := newWire(conn, r, link)
	if err != nil {
		o.logf("can't make its wire: %v", err)
		return
	}
	link.Connect(w)
	s, err := o.network(link)
	if err != nil {
		o.logf("can't make its network: %v", err)
		return
	}
	defer s.Destroy()
	o.logf("connected")
	err = w.run()
	o.logf("disconnected (%v)", err)
}

func main() {
	sock := flag.String("socket", "", "Unix socket the VMs' vsock forward connects to")
	flag.Parse()
	if *sock == "" {
		log.Fatal("-socket is required")
	}
	log.SetFlags(log.LstdFlags)
	// gvisor-tap-vsock logs through logrus, at Error for every failed UDP datagram: unthrottled, so a
	// guest could fill the log. This program's own log (with its rate limit) says what matters.
	logrus.SetLevel(logrus.FatalLevel)
	allFlows = make(chan struct{}, *maxTotal)

	if err := os.MkdirAll(filepath.Dir(*sock), 0o700); err != nil {
		log.Fatal(err)
	}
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
		serveOrb(conn, rw.Reader)
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-stop
		_ = ln.Close()
		_ = os.Remove(*sock)
		os.Exit(0)
	}()

	log.Printf("listening on %s; DNS to %s; %d flows per orb, %d in all", *sock, *dnsUpstream, *maxFlows, *maxTotal)
	log.Fatal(srv.Serve(ln))
}
