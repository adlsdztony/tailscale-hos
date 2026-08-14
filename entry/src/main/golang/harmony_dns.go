package main

/*
#cgo LDFLAGS: -lnet_connection
#include <stdio.h>
#include <string.h>
#include <network/netmanager/net_connection.h>

static int hosGetUnderlayDNS(int netID, char *output, size_t outputSize) {
	NetConn_NetHandle handle = { .netId = netID };
	NetConn_ConnectionProperties properties = {0};
	int result = OH_NetConn_GetConnectionProperties(&handle, &properties);
	if (result != 0) {
		return result;
	}

	size_t used = 0;
	for (int i = 0; i < properties.dnsListSize && i < NETCONN_MAX_ADDR_SIZE; i++) {
		const char *address = properties.dnsList[i].address;
		if (address[0] == '\0') {
			continue;
		}
		int written = snprintf(output + used, outputSize - used, "%s%s", used == 0 ? "" : "\n", address);
		if (written < 0 || (size_t)written >= outputSize - used) {
			return -1;
		}
		used += (size_t)written;
	}
	return 0;
}
*/
import "C"

import (
	"fmt"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"unsafe"

	"tailscale.com/net/dns"
)

const harmonyUnderlayNetIDEnv = "TS_HARMONY_UNDERLAY_NET_ID"

func harmonyDNSBaseConfig() (dns.OSConfig, error) {
	netID, err := strconv.Atoi(os.Getenv(harmonyUnderlayNetIDEnv))
	if err != nil || netID < 0 {
		return dns.OSConfig{}, fmt.Errorf("invalid HarmonyOS underlay network ID")
	}

	buffer := make([]byte, 2048)
	result := C.hosGetUnderlayDNS(C.int(netID), (*C.char)(unsafe.Pointer(&buffer[0])), C.size_t(len(buffer)))
	if result != 0 {
		return dns.OSConfig{}, fmt.Errorf("read HarmonyOS underlay DNS: %d", int(result))
	}

	config := dns.OSConfig{}
	for _, value := range strings.Fields(C.GoString((*C.char)(unsafe.Pointer(&buffer[0])))) {
		address, err := netip.ParseAddr(value)
		if err != nil {
			return dns.OSConfig{}, fmt.Errorf("parse HarmonyOS DNS address %q: %w", value, err)
		}
		config.Nameservers = append(config.Nameservers, address.Unmap())
	}
	if len(config.Nameservers) == 0 {
		return dns.OSConfig{}, fmt.Errorf("HarmonyOS underlay reported no DNS servers")
	}
	return config, nil
}
