//go:build linux

package main

import (
	"bytes"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
)

func testTUNPair(t *testing.T) (int, int) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM|unix.SOCK_NONBLOCK|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(fds[1]) })
	return fds[0], fds[1]
}

func awaitTUNPoll(t *testing.T, device *harmonyTUN) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		device.mu.RLock()
		polling := device.polling
		device.mu.RUnlock()
		if polling > 0 {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("reader did not enter poll")
}

func readTUNPacket(device *harmonyTUN) ([]byte, error) {
	buf := make([]byte, harmonyMTU+2*tun.ReadPacketSpacing)
	meta := make([]tun.ReadPacket, device.BatchSize())
	n, err := device.Read(buf, meta)
	if err != nil {
		return nil, err
	}
	if n != 1 || meta[0].Offset != tun.ReadPacketSpacing {
		return nil, errors.New("invalid packet metadata")
	}
	return buf[meta[0].Offset : meta[0].Offset+meta[0].Size], nil
}

func TestTUNBatchSpacingAndShortTail(t *testing.T) {
	fd, peer := testTUNPair(t)
	device, err := newHarmonyTUNFromFD(fd, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer device.Close()
	want := [][]byte{[]byte("first"), bytes.Repeat([]byte{2}, harmonyMTU), bytes.Repeat([]byte{3}, harmonyMTU)}
	for _, pkt := range want {
		if _, err := unix.Write(peer, pkt); err != nil {
			t.Fatal(err)
		}
	}
	meta := make([]tun.ReadPacket, device.BatchSize())
	const gap = tun.ReadPacketSpacing
	// The third datagram would be truncated by one byte if read this round.
	buf := make([]byte, len(want[0])+2*harmonyMTU+4*gap-1)
	if _, err := device.Read(buf[:harmonyMTU+2*gap-1], meta); !errors.Is(err, tun.ErrTooManySegments) {
		t.Fatalf("short slab: %v", err)
	}
	n, err := device.Read(buf, meta)
	if n != 2 || err != nil {
		t.Fatalf("read batch: %d, %v", n, err)
	}
	next := gap
	for i, p := range meta[:n] {
		if p.Offset != next || p.Offset+p.Size+gap > len(buf) || !bytes.Equal(buf[p.Offset:p.Offset+p.Size], want[i]) {
			t.Fatalf("packet %d: %+v", i, p)
		}
		next = p.Offset + p.Size + gap
	}
	last, err := readTUNPacket(device)
	if err != nil || !bytes.Equal(last, want[2]) {
		t.Fatalf("datagram lost or truncated: %d, %v", len(last), err)
	}
}

func TestTUNDetachReleasesBlockedFDAndResumes(t *testing.T) {
	fd, _ := testTUNPair(t)
	device, err := newHarmonyTUNFromFD(fd, func(reason string) { t.Errorf("unexpected invalidation: %s", reason) })
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { device.Close() })
	packet := []byte("replacement packet")
	result := make(chan error, 1)
	go func() {
		buf, err := readTUNPacket(device)
		if err == nil && !bytes.Equal(buf, packet) {
			err = errors.New("replacement packet was lost or corrupted")
		}
		result <- err
	}()
	awaitTUNPoll(t, device)
	detached := make(chan error, 1)
	go func() { detached <- device.DetachFD() }()
	select {
	case err := <-detached:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("detach blocked behind poll")
	}
	if _, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); err != unix.EBADF {
		t.Fatalf("old fd still open after detach: %v", err)
	}
	if err := device.DetachFD(); err != nil {
		t.Fatalf("repeated detach: %v", err)
	}
	if !device.NeedsRecovery() {
		t.Fatal("detached device is not paused")
	}
	if n, err := device.Write([][]byte{packet}, 0); n != 1 || err != nil {
		t.Fatalf("write during replacement must drop without error: %d, %v", n, err)
	}
	select {
	case err := <-result:
		t.Fatalf("detach terminated wireguard reader: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	newFD, peer := testTUNPair(t)
	if err := device.ReplaceFD(newFD); err != nil {
		t.Fatal(err)
	}
	if _, err := unix.Write(peer, packet); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-result:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("replacement did not wake reader")
	}
	if n, err := device.Write([][]byte{packet}, 0); n != 1 || err != nil {
		t.Fatalf("replacement write: %d, %v", n, err)
	}
	buf := make([]byte, 128)
	n, err := unix.Read(peer, buf)
	if err != nil || !bytes.Equal(buf[:max(n, 0)], packet) {
		t.Fatalf("replacement write did not reach peer: %d, %v", n, err)
	}
}

func TestTUNCloseWhileDetached(t *testing.T) {
	fd, _ := testTUNPair(t)
	device, err := newHarmonyTUNFromFD(fd, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { device.Close() })
	result := make(chan error, 1)
	go func() {
		_, err := readTUNPacket(device)
		result <- err
	}()
	awaitTUNPoll(t, device)
	if err := device.DetachFD(); err != nil {
		t.Fatal(err)
	}
	device.Close()
	select {
	case err := <-result:
		if !errors.Is(err, os.ErrClosed) {
			t.Fatalf("close returned %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("shutdown did not wake detached reader")
	}
	newFD, _ := testTUNPair(t)
	if err := device.ReplaceFD(newFD); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("closed device accepted replacement: %v", err)
	}
	if _, err := unix.FcntlInt(uintptr(newFD), unix.F_GETFD, 0); err != unix.EBADF {
		t.Fatalf("failed replacement leaked fd: %v", err)
	}
}

func TestTUNDetachConcurrentClose(t *testing.T) {
	for range 50 {
		fd, _ := testTUNPair(t)
		device, err := newHarmonyTUNFromFD(fd, nil)
		if err != nil {
			t.Fatal(err)
		}
		result := make(chan error, 1)
		go func() {
			_, err := readTUNPacket(device)
			result <- err
		}()
		awaitTUNPoll(t, device)
		detached := make(chan error, 1)
		go func() { detached <- device.DetachFD() }()
		device.Close()
		select {
		case <-detached:
		case <-time.After(time.Second):
			t.Fatal("detach/close race blocked")
		}
		select {
		case err := <-result:
			if !errors.Is(err, os.ErrClosed) {
				t.Fatalf("reader after close: %v", err)
			}
		case <-time.After(time.Second):
			t.Fatal("reader stuck after detach/close race")
		}
	}
}
