// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

//go:build linux && !android

package netns

/*
#cgo LDFLAGS: -lnet_connection
#include <network/netmanager/net_connection.h>

static int hosBindSocketToNetwork(int fd, int netId) {
	NetConn_NetHandle handle = { .netId = netId };
	return OH_NetConn_BindSocket(fd, &handle);
}
*/
import "C"

import (
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"
	"tailscale.com/net/netmon"
	"tailscale.com/types/logger"
)

const harmonyUnderlayNetIDEnv = "TS_HARMONY_UNDERLAY_NET_ID"

// UseSocketMark reports whether Linux SO_MARK routing is active. HarmonyOS
// applications instead bind each transport socket to the captured underlay.
func UseSocketMark() bool {
	return false
}

func control(logger.Logf, *netmon.Monitor) func(network, address string, c syscall.RawConn) error {
	return controlC
}

func controlC(network, address string, c syscall.RawConn) error {
	if isLocalhost(address) {
		return nil
	}
	netID, err := strconv.Atoi(os.Getenv(harmonyUnderlayNetIDEnv))
	if err != nil || netID < 0 {
		return fmt.Errorf("invalid HarmonyOS underlay network ID")
	}

	var bindErr error
	if err := c.Control(func(fd uintptr) {
		if result := int(C.hosBindSocketToNetwork(C.int(fd), C.int(netID))); result != 0 {
			bindErr = fmt.Errorf("OH_NetConn_BindSocket(%d): %d", fd, result)
		}
	}); err != nil {
		return fmt.Errorf("RawConn.Control on %T: %w", c, err)
	}
	return bindErr
}

// Keep the upstream v1.106.7 PeerAPI listener restriction when replacing
// netns_linux.go. Underlay binding applies only to outbound transport sockets.
func SetListenConfigInterfaceName(lc *net.ListenConfig, ifName string) error {
	if lc == nil {
		return errors.New("nil ListenConfig")
	}
	if lc.Control != nil {
		return errors.New("ListenConfig.Control already set")
	}
	lc.Control = func(network, address string, c syscall.RawConn) error {
		var sockErr error
		err := c.Control(func(fd uintptr) {
			sockErr = unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, ifName)
		})
		if sockErr != nil {
			log.Printf("[unexpected] netns: SO_BINDTODEVICE(%q) on %v %v: %v", ifName, network, address, sockErr)
		}
		if err != nil {
			return fmt.Errorf("RawConn.Control on %T: %w", c, err)
		}
		return nil
	}
	return nil
}
