//go:build darwin

// macfwd is a research prototype of gvforwarder for macOS guests: the guest's end of vmpal-netproxy.
//
// macOS has no tap device, so the guest gets a fake Ethernet pair instead (feth, root only):
//
//	ifconfig feth0 create; ifconfig feth1 create; ifconfig feth1 peer feth0
//	ifconfig feth0 lladdr 5a:94:ef:e4:0c:ee up; ifconfig feth1 up
//	ipconfig set feth0 DHCP
//
// The system's stack uses feth0. macfwd reads and writes feth1's frames through BPF and carries
// them over vsock to port 1024 on the host (CID 2) in gvforwarder's framing: an HTTP POST to
// /connect, then each frame as a 2-byte little-endian length and the frame. vmpal-netproxy sees the
// same Ethernet, ARP and DHCP as from a Linux orb, so it needs no change.
//
//	macfwd [-iface feth1] [-port 1024]
package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

var (
	iface = flag.String("iface", "feth1", "the host side of the feth pair")
	port  = flag.Uint("port", 1024, "vsock port on the host that VMPal forwards to vmpal-netproxy")
)

const maxFrame = 1500 + 14 + 4

// openBPF opens a BPF device on iface that delivers each frame at once, takes frames with their own
// source address, and doesn't hand back the frames macfwd itself writes.
func openBPF(name string) (*os.File, int, error) {
	var fd int
	var err error
	for i := 0; i < 256; i++ {
		fd, err = unix.Open(fmt.Sprintf("/dev/bpf%d", i), unix.O_RDWR, 0)
		if err == nil || !errors.Is(err, unix.EBUSY) {
			break
		}
	}
	if err != nil {
		return nil, 0, fmt.Errorf("open bpf: %w", err)
	}
	blen := 1 << 16
	if err := unix.IoctlSetPointerInt(fd, unix.BIOCSBLEN, blen); err != nil {
		return nil, 0, fmt.Errorf("BIOCSBLEN: %w", err)
	}
	var ifr [32]byte
	copy(ifr[:16], name)
	if _, _, e := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), unix.BIOCSETIF, uintptr(unsafe.Pointer(&ifr[0]))); e != 0 {
		return nil, 0, fmt.Errorf("BIOCSETIF %s: %w", name, e)
	}
	for _, o := range []struct {
		req uint
		v   int
	}{{unix.BIOCIMMEDIATE, 1}, {unix.BIOCSHDRCMPLT, 1}, {unix.BIOCSSEESENT, 0}} {
		if err := unix.IoctlSetPointerInt(fd, o.req, o.v); err != nil {
			return nil, 0, fmt.Errorf("bpf ioctl %#x: %w", o.req, err)
		}
	}
	return os.NewFile(uintptr(fd), "bpf"), blen, nil
}

func dialHost(port uint32) (*os.File, error) {
	fd, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM, 0)
	if err != nil {
		return nil, fmt.Errorf("vsock socket: %w", err)
	}
	if err := unix.Connect(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_HOST, Port: port}); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("vsock connect 2:%d: %w", port, err)
	}
	return os.NewFile(uintptr(fd), "vsock"), nil
}

// fromGuest copies frames the guest's stack sent out feth0 (BPF records on feth1) to the host.
func fromGuest(bpf *os.File, blen int, host io.Writer) error {
	buf := make([]byte, blen)
	out := make([]byte, 2+maxFrame)
	for {
		n, err := bpf.Read(buf)
		if err != nil {
			return fmt.Errorf("bpf read: %w", err)
		}
		// Records: struct bpf_hdr {timeval32 tstamp; u32 caplen; u32 datalen; u16 hdrlen}, each
		// padded to 4 bytes (BPF_WORDALIGN).
		for off := 0; off+18 <= n; {
			caplen := int(binary.LittleEndian.Uint32(buf[off+8:]))
			hdrlen := int(binary.LittleEndian.Uint16(buf[off+16:]))
			frame := buf[off+hdrlen : off+hdrlen+caplen]
			if len(frame) <= maxFrame {
				binary.LittleEndian.PutUint16(out, uint16(len(frame)))
				copy(out[2:], frame)
				if _, err := host.Write(out[:2+len(frame)]); err != nil {
					return fmt.Errorf("vsock write: %w", err)
				}
			}
			off += (hdrlen + caplen + 3) &^ 3
		}
	}
}

// toGuest copies the host's frames into feth1, which delivers them to feth0.
func toGuest(host io.Reader, bpf *os.File) error {
	var size [2]byte
	buf := make([]byte, 1<<16)
	for {
		if _, err := io.ReadFull(host, size[:]); err != nil {
			return fmt.Errorf("vsock read: %w", err)
		}
		n := int(binary.LittleEndian.Uint16(size[:]))
		if _, err := io.ReadFull(host, buf[:n]); err != nil {
			return fmt.Errorf("vsock read: %w", err)
		}
		if _, err := bpf.Write(buf[:n]); err != nil {
			return fmt.Errorf("bpf write: %w", err)
		}
	}
}

func run() error {
	host, err := dialHost(uint32(*port))
	if err != nil {
		return err
	}
	defer host.Close()
	if _, err := io.WriteString(host, "POST /connect HTTP/1.1\r\nHost: vsock\r\nContent-Length: 0\r\n\r\n"); err != nil {
		return err
	}
	bpf, blen, err := openBPF(*iface)
	if err != nil {
		return err
	}
	defer bpf.Close()
	log.Printf("connected: %s <-> vsock 2:%d", *iface, *port)
	errc := make(chan error, 2)
	go func() { errc <- fromGuest(bpf, blen, host) }()
	go func() { errc <- toGuest(host, bpf) }()
	return <-errc
}

func main() {
	flag.Parse()
	for {
		if err := run(); err != nil {
			log.Print(err)
		}
		time.Sleep(time.Second) // the host restarted netproxy, or the VM resumed: redial
	}
}
