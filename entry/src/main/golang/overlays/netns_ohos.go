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
	"fmt"
	"os"
	"strconv"
	"syscall"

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
