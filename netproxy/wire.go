package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"syscall"

	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// wire carries one orb's Ethernet frames between its connection and its stack, in gvforwarder's
// framing (HyperKit: a 2-byte little-endian length, then the frame). It stands in for upstream's
// tap.Switch, which learns every source MAC a guest sends and keeps it until disconnect, so a guest
// could grow that table without limit. There is one guest per wire: frames not from guestMAC, or
// not to the gateway or broadcast, are dropped.
type wire struct {
	conn  net.Conn
	r     *bufio.Reader // the hijacked connection's reader, which may already hold frames
	link  *tap.LinkEndpoint
	guest tcpip.LinkAddress
	gw    tcpip.LinkAddress

	mu sync.Mutex // one frame at a time onto conn
}

// maxFrame is the largest frame the guest can send at mtu 1500 (Ethernet header and an 802.1Q tag);
// anything larger is read and dropped.
const maxFrame = mtu + header.EthernetMinimumSize + 4

// DeliverNetworkPacket sends a frame from the stack to the guest (tap.NetworkSwitch).
func (w *wire) DeliverNetworkPacket(_ tcpip.NetworkProtocolNumber, pkt *stack.PacketBuffer) {
	view := pkt.ToView()
	defer view.Release()
	frame := view.AsSlice()
	buf := make([]byte, 2+len(frame))
	binary.LittleEndian.PutUint16(buf, uint16(len(frame)))
	copy(buf[2:], frame)

	w.mu.Lock()
	defer w.mu.Unlock()
	for {
		_, err := w.conn.Write(buf)
		if errors.Is(err, syscall.ENOBUFS) { // the socket's buffer is full: try again, as upstream does
			continue
		}
		if err != nil {
			_ = w.conn.Close() // the read loop then ends and the orb is torn down
		}
		return
	}
}

// run reads the guest's frames into the stack until the connection ends.
func (w *wire) run() error {
	var size [2]byte
	buf := make([]byte, 1<<16)
	for {
		if _, err := io.ReadFull(w.r, size[:]); err != nil {
			return err
		}
		n := int(binary.LittleEndian.Uint16(size[:]))
		if _, err := io.ReadFull(w.r, buf[:n]); err != nil {
			return err
		}
		if n < header.EthernetMinimumSize || n > maxFrame {
			continue
		}
		eth := header.Ethernet(buf[:n])
		if eth.SourceAddress() != w.guest {
			continue
		}
		if dst := eth.DestinationAddress(); dst != w.gw && dst != header.EthernetBroadcastAddress {
			continue
		}
		data := buffer.MakeWithData(append([]byte(nil), buf[header.EthernetMinimumSize:n]...))
		pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: data})
		w.link.DeliverNetworkPacket(eth.Type(), pkt)
		pkt.DecRef()
	}
}

func newWire(conn net.Conn, r *bufio.Reader, link *tap.LinkEndpoint) (*wire, error) {
	guest, err := net.ParseMAC(guestMAC)
	if err != nil {
		return nil, fmt.Errorf("guest MAC: %w", err)
	}
	return &wire{conn: conn, r: r, link: link, guest: tcpip.LinkAddress(guest), gw: link.LinkAddress()}, nil
}
