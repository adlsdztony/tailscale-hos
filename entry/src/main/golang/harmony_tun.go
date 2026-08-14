package main

import (
	"fmt"
	"os"
	"sync"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
)

// harmonyTUN avoids Linux TUN ioctls that HarmonyOS blocks for application
// processes. VpnConnection already configured the interface and owns its
// platform lifecycle; the Go core only needs packet I/O over the supplied fd.
type harmonyTUN struct {
	mu         sync.RWMutex
	file       *os.File
	fd         int
	events     chan tun.Event
	closeOnce  sync.Once
	closed     bool
	generation uint64
}

func newHarmonyTUNFromFD(fd int) (*harmonyTUN, error) {
	file, err := prepareHarmonyTUNFile(fd)
	if err != nil {
		return nil, err
	}
	device := &harmonyTUN{
		file:       file,
		fd:         fd,
		events:     make(chan tun.Event, 2),
		generation: 1,
	}
	device.events <- tun.EventUp
	return device, nil
}

func prepareHarmonyTUNFile(fd int) (*os.File, error) {
	file := os.NewFile(uintptr(fd), "vpn-tun")
	if file == nil {
		return nil, fmt.Errorf("invalid HarmonyOS TUN fd %d", fd)
	}
	if err := unix.SetNonblock(fd, true); err != nil {
		file.Close()
		return nil, fmt.Errorf("set HarmonyOS TUN nonblocking: %w", err)
	}
	return file, nil
}

func (t *harmonyTUN) File() *os.File {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.file
}

func (t *harmonyTUN) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	if len(bufs) == 0 || len(sizes) == 0 {
		return 0, nil
	}
	for {
		t.mu.RLock()
		if t.closed {
			t.mu.RUnlock()
			return 0, os.ErrClosed
		}
		fd := t.fd
		generation := t.generation
		t.mu.RUnlock()

		pollFD := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
		if _, err := unix.Poll(pollFD, 250); err != nil {
			if err == unix.EINTR {
				continue
			}
			return 0, err
		}

		t.mu.RLock()
		current := !t.closed && t.fd == fd && t.generation == generation
		if !current {
			t.mu.RUnlock()
			continue
		}
		if pollFD[0].Revents&unix.POLLIN == 0 {
			t.mu.RUnlock()
			continue
		}
		n, err := unix.Read(fd, bufs[0][offset:])
		t.mu.RUnlock()
		if err == unix.EAGAIN || err == unix.EINTR {
			continue
		}
		sizes[0] = n
		if n > 0 {
			return 1, err
		}
		if err != nil {
			return 0, err
		}
	}
}

func (t *harmonyTUN) Write(bufs [][]byte, offset int) (int, error) {
	if len(bufs) == 0 {
		return 0, nil
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	if t.closed {
		return 0, os.ErrClosed
	}
	written := 0
	for _, buf := range bufs {
		if _, err := unix.Write(t.fd, buf[offset:]); err != nil {
			if err == unix.EAGAIN {
				return len(bufs), nil
			}
			return written, err
		}
		written++
	}
	return written, nil
}

func (t *harmonyTUN) MTU() (int, error) { return 1280, nil }

func (t *harmonyTUN) Name() (string, error) { return "vpn-tun", nil }

func (t *harmonyTUN) Events() <-chan tun.Event { return t.events }

func (t *harmonyTUN) Close() error {
	var err error
	t.closeOnce.Do(func() {
		t.mu.Lock()
		t.closed = true
		file := t.file
		t.file = nil
		t.fd = -1
		t.mu.Unlock()
		if file != nil {
			err = file.Close()
		}
		select {
		case t.events <- tun.EventDown:
		default:
		}
	})
	return err
}

// ReplaceFD swaps the platform-configured TUN without recreating wgengine.
// It takes ownership of fd whether the operation succeeds or fails.
func (t *harmonyTUN) ReplaceFD(fd int) error {
	file, err := prepareHarmonyTUNFile(fd)
	if err != nil {
		return err
	}
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		file.Close()
		return os.ErrClosed
	}
	oldFile := t.file
	t.file = file
	t.fd = fd
	t.generation++
	t.mu.Unlock()
	if oldFile != nil {
		oldFile.Close()
	}
	select {
	case t.events <- tun.EventUp:
	default:
	}
	return nil
}

func (t *harmonyTUN) BatchSize() int { return 1 }

var _ tun.Device = (*harmonyTUN)(nil)
