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
	readMu            sync.Mutex
	mu                sync.RWMutex
	pollIdle          *sync.Cond
	polling           int
	file              *os.File
	fd                int
	wakeRead          int
	wakeWrite         int
	readers           int
	wakeClosed        bool
	needsRecovery     bool
	invalidGeneration uint64
	onInvalid         func(string)
	events            chan tun.Event
	closeOnce         sync.Once
	closed            bool
	generation        uint64
}

func newHarmonyTUNFromFD(fd int, onInvalid func(string)) (*harmonyTUN, error) {
	file, err := prepareHarmonyTUNFile(fd)
	if err != nil {
		return nil, err
	}
	wakeFDs := []int{-1, -1}
	if err := unix.Pipe2(wakeFDs, unix.O_CLOEXEC|unix.O_NONBLOCK); err != nil {
		file.Close()
		return nil, fmt.Errorf("create HarmonyOS TUN wake pipe: %w", err)
	}
	device := &harmonyTUN{
		file:       file,
		fd:         fd,
		wakeRead:   wakeFDs[0],
		wakeWrite:  wakeFDs[1],
		onInvalid:  onInvalid,
		events:     make(chan tun.Event, 2),
		generation: 1,
	}
	device.pollIdle = sync.NewCond(&device.mu)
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

const harmonyMTU = 1280

func (t *harmonyTUN) Read(slab []byte, descriptors []tun.ReadPacket) (int, error) {
	const gap = tun.ReadPacketSpacing
	if len(descriptors) == 0 || len(slab) < harmonyMTU+2*gap {
		return 0, tun.ErrTooManySegments
	}
	// A single reader owns the wake pipe. Multiple pollers could otherwise
	// consume each other's wakeup while a platform replacement waits for them.
	t.readMu.Lock()
	defer t.readMu.Unlock()
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return 0, os.ErrClosed
	}
	t.readers++
	t.mu.Unlock()
	defer t.finishRead()

	maxPackets := min(t.BatchSize(), len(descriptors))
	var liveness tunReadLivenessGuard
	for {
		t.mu.Lock()
		if t.closed {
			t.mu.Unlock()
			return 0, os.ErrClosed
		}
		fd := t.fd
		wakeRead := t.wakeRead
		generation := t.generation
		needsRecovery := t.needsRecovery && t.invalidGeneration == generation
		if !needsRecovery {
			t.polling++
		}
		t.mu.Unlock()
		if needsRecovery {
			if waitErr := t.markInvalidAndWait(generation, wakeRead, "TUN generation is awaiting replacement"); waitErr != nil {
				return 0, waitErr
			}
			liveness.reset()
			continue
		}

		pollFDs := []unix.PollFd{
			{Fd: int32(fd), Events: unix.POLLIN},
			{Fd: int32(wakeRead), Events: unix.POLLIN},
		}
		_, pollErr := unix.Poll(pollFDs, -1)
		t.mu.Lock()
		t.polling--
		t.pollIdle.Broadcast()
		t.mu.Unlock()
		if err := pollErr; err != nil {
			if err == unix.EINTR {
				continue
			}
			if waitErr := t.markInvalidAndWait(generation, wakeRead,
				fmt.Sprintf("TUN poll failed: %v", err)); waitErr != nil {
				return 0, waitErr
			}
			continue
		}
		if pollFDs[1].Revents != 0 {
			drainWakeFD(wakeRead)
		}

		t.mu.RLock()
		current := !t.closed && t.fd == fd && t.generation == generation
		if t.closed {
			t.mu.RUnlock()
			return 0, os.ErrClosed
		}
		if !current {
			t.mu.RUnlock()
			continue
		}
		if pollFDs[0].Revents&(unix.POLLERR|unix.POLLHUP|unix.POLLNVAL) != 0 {
			t.mu.RUnlock()
			if waitErr := t.markInvalidAndWait(generation, wakeRead,
				fmt.Sprintf("TUN poll reported invalid events %#x", pollFDs[0].Revents)); waitErr != nil {
				return 0, waitErr
			}
			continue
		}
		if pollFDs[0].Revents&unix.POLLIN == 0 {
			t.mu.RUnlock()
			continue
		}

		packets := 0
		var readErr error
		wouldBlock := false
		// Reserve WireGuard headroom and tailroom. TUN reads consume a
		// whole datagram, so never start a read into a sub-MTU remainder.
		offset := gap
		for packets < maxPackets && len(slab)-offset >= harmonyMTU+gap {
			n, err := unix.Read(fd, slab[offset:len(slab)-gap])
			if err == unix.EAGAIN {
				wouldBlock = true
				break
			}
			if err == unix.EINTR {
				continue
			}
			if err = normalizeTUNRead(n, err); err != nil {
				readErr = err
				break
			}
			descriptors[packets] = tun.ReadPacket{Offset: offset, Size: n}
			offset += n + gap
			packets++
		}
		t.mu.RUnlock()
		if packets > 0 {
			if readErr != nil {
				t.markInvalid(generation, fmt.Sprintf("TUN read failed after packets: %v", readErr))
			}
			return packets, nil
		}
		if readErr != nil {
			if waitErr := t.markInvalidAndWait(generation, wakeRead,
				fmt.Sprintf("TUN read failed: %v", readErr)); waitErr != nil {
				return 0, waitErr
			}
			liveness.reset()
			continue
		}
		if wouldBlock && liveness.observeEmptyRead() {
			if waitErr := t.markInvalidAndWait(generation, wakeRead,
				"TUN repeatedly became readable without packets"); waitErr != nil {
				return 0, waitErr
			}
			liveness.reset()
		}
	}
}

func (t *harmonyTUN) markInvalidAndWait(generation uint64, wakeRead int, reason string) error {
	notify := false
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return os.ErrClosed
	}
	if t.generation != generation {
		t.mu.Unlock()
		return nil
	}
	if !t.needsRecovery || t.invalidGeneration != generation {
		t.needsRecovery = true
		t.invalidGeneration = generation
		notify = true
	}
	onInvalid := t.onInvalid
	t.mu.Unlock()
	if notify && onInvalid != nil {
		onInvalid(reason)
	}

	for {
		pollFD := []unix.PollFd{{Fd: int32(wakeRead), Events: unix.POLLIN}}
		if _, err := unix.Poll(pollFD, -1); err != nil {
			if err == unix.EINTR {
				continue
			}
			t.mu.RLock()
			closed := t.closed
			changed := t.generation != generation
			t.mu.RUnlock()
			if closed {
				return os.ErrClosed
			}
			if changed {
				return nil
			}
			return fmt.Errorf("wait for replacement HarmonyOS TUN fd: %w", err)
		}
		if pollFD[0].Revents&unix.POLLIN != 0 {
			drainWakeFD(wakeRead)
		}
		t.mu.RLock()
		closed := t.closed
		changed := t.generation != generation
		t.mu.RUnlock()
		if closed {
			return os.ErrClosed
		}
		if changed {
			return nil
		}
		if pollFD[0].Revents&(unix.POLLERR|unix.POLLHUP|unix.POLLNVAL) != 0 {
			return fmt.Errorf("HarmonyOS TUN wake pipe became invalid (events %#x)", pollFD[0].Revents)
		}
	}
}

func signalWakeFD(fd int) {
	if fd < 0 {
		return
	}
	_, _ = unix.Write(fd, []byte{1})
}

func drainWakeFD(fd int) {
	buffer := make([]byte, 32)
	for {
		_, err := unix.Read(fd, buffer)
		if err != nil {
			return
		}
	}
}

func (t *harmonyTUN) finishRead() {
	wakeRead := -1
	wakeWrite := -1
	t.mu.Lock()
	t.readers--
	if t.closed && t.readers == 0 && !t.wakeClosed {
		t.wakeClosed = true
		wakeRead = t.wakeRead
		wakeWrite = t.wakeWrite
		t.wakeRead = -1
		t.wakeWrite = -1
	}
	t.mu.Unlock()
	if wakeRead >= 0 {
		_ = unix.Close(wakeRead)
	}
	if wakeWrite >= 0 {
		_ = unix.Close(wakeWrite)
	}
}

func (t *harmonyTUN) Write(bufs [][]byte, offset int) (int, error) {
	if len(bufs) == 0 {
		return 0, nil
	}
	t.mu.RLock()
	if t.closed {
		t.mu.RUnlock()
		return 0, os.ErrClosed
	}
	if t.needsRecovery {
		t.mu.RUnlock()
		return len(bufs), nil
	}
	fd := t.fd
	generation := t.generation
	written := 0
	for _, buf := range bufs {
		if _, err := unix.Write(fd, buf[offset:]); err != nil {
			if err == unix.EAGAIN {
				t.mu.RUnlock()
				return written, nil
			}
			t.mu.RUnlock()
			t.markInvalid(generation, fmt.Sprintf("TUN write failed: %v", err))
			// Packets cannot be delivered until HarmonyOS supplies a replacement
			// fd. Treat them as dropped to avoid a per-packet error loop.
			return len(bufs), nil
		}
		written++
	}
	t.mu.RUnlock()
	return written, nil
}

func (t *harmonyTUN) markInvalid(generation uint64, reason string) {
	notify := false
	t.mu.Lock()
	if !t.closed && t.generation == generation &&
		(!t.needsRecovery || t.invalidGeneration != generation) {
		t.needsRecovery = true
		t.invalidGeneration = generation
		notify = true
	}
	onInvalid := t.onInvalid
	t.mu.Unlock()
	if notify && onInvalid != nil {
		onInvalid(reason)
	}
}

func (t *harmonyTUN) NeedsRecovery() bool {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.needsRecovery
}

func (t *harmonyTUN) MTU() (int, error) { return harmonyMTU, nil }

func (t *harmonyTUN) Name() (string, error) { return "vpn-tun", nil }

func (t *harmonyTUN) Events() <-chan tun.Event { return t.events }

// DetachFD releases our duplicate before VpnConnection.destroy/create. Keeping
// it until ReplaceFD pins the old kernel TUN and makes the next TUNSETIFF fail
// with EBUSY on newer HarmonyOS releases. Keep wgengine's reader alive, blocked
// on the wake pipe, and drop writes until a replacement has been installed.
func (t *harmonyTUN) DetachFD() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return os.ErrClosed
	}
	if t.file == nil {
		return nil
	}
	file := t.file
	t.file = nil
	t.fd = -1
	t.generation++
	t.needsRecovery = true
	t.invalidGeneration = t.generation
	signalWakeFD(t.wakeWrite)
	// poll holds a kernel reference even after close(fd). Wait for its wakeup
	// before returning to ArkTS so no old reference survives into create().
	for t.polling > 0 {
		t.pollIdle.Wait()
	}
	return file.Close()
}

func (t *harmonyTUN) Close() error {
	var err error
	t.closeOnce.Do(func() {
		wakeRead := -1
		wakeWrite := -1
		wakeSignal := -1
		t.mu.Lock()
		t.closed = true
		file := t.file
		t.file = nil
		t.fd = -1
		if t.readers == 0 && !t.wakeClosed {
			t.wakeClosed = true
			wakeRead = t.wakeRead
			wakeWrite = t.wakeWrite
			t.wakeRead = -1
			t.wakeWrite = -1
		} else {
			wakeSignal = t.wakeWrite
		}
		t.mu.Unlock()
		signalWakeFD(wakeSignal)
		if file != nil {
			err = file.Close()
		}
		if wakeRead >= 0 {
			_ = unix.Close(wakeRead)
		}
		if wakeWrite >= 0 {
			_ = unix.Close(wakeWrite)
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
	if err := t.DetachFD(); err != nil {
		file.Close()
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
	t.needsRecovery = false
	wakeWrite := t.wakeWrite
	t.mu.Unlock()
	signalWakeFD(wakeWrite)
	if oldFile != nil {
		oldFile.Close()
	}
	select {
	case t.events <- tun.EventUp:
	default:
	}
	return nil
}

func (t *harmonyTUN) BatchSize() int { return 16 }

var _ tun.Device = (*harmonyTUN)(nil)
