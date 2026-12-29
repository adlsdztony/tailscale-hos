package main

/*
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
*/
import "C"

import (
	"fmt"
	"os"
	"runtime"
	"strconv"
	"time"
	"unsafe"

	"tailscale.com/version"
)

//export HosTailscaleVersion
func HosTailscaleVersion() *C.char {
	return C.CString(fmt.Sprintf("%s %s/%s Tailscale %s", runtime.Version(), runtime.GOOS, runtime.GOARCH, version.Long()))
}

//export HosTailscaleProbeTunFd
func HosTailscaleProbeTunFd(fd C.int) C.int {
	duplicate := C.dup(fd)
	if duplicate < 0 {
		return 0
	}
	C.close(duplicate)
	return 1
}

//export HosTailscaleStart
func HosTailscaleStart(fd C.int, stateDir *C.char, authKey *C.char, underlayNetID C.int, hostname *C.char) *C.char {
	if underlayNetID < 0 {
		return C.CString("invalid HarmonyOS underlay network ID")
	}
	if err := os.Setenv("TS_HARMONY_UNDERLAY_NET_ID", strconv.Itoa(int(underlayNetID))); err != nil {
		return C.CString("failed to configure the HarmonyOS underlay network")
	}
	duplicate := C.dup(fd)
	if duplicate < 0 {
		return C.CString("failed to duplicate the HarmonyOS TUN fd")
	}
	if err := startTailscale(int(duplicate), C.GoString(stateDir), C.GoString(authKey), C.GoString(hostname)); err != nil {
		return C.CString(err.Error())
	}
	return C.CString("")
}

//export HosTailscaleStatus
func HosTailscaleStatus() *C.char {
	return C.CString(tailscaleStatusJSON())
}

//export HosTailscaleWaitStatus
func HosTailscaleWaitStatus(after C.ulonglong, timeoutMillis C.int) *C.char {
	timeout := time.Duration(timeoutMillis) * time.Millisecond
	return C.CString(waitTailscaleStatusJSON(uint64(after), timeout))
}

//export HosTailscaleDetachTunFd
func HosTailscaleDetachTunFd() *C.char {
	if err := detachTailscaleTun(); err != nil {
		return C.CString(err.Error())
	}
	return C.CString("")
}

//export HosTailscaleReplaceTunFd
func HosTailscaleReplaceTunFd(fd C.int) *C.char {
	duplicate := C.dup(fd)
	if duplicate < 0 {
		return C.CString("failed to duplicate the replacement HarmonyOS TUN fd")
	}
	if err := replaceTailscaleTun(int(duplicate)); err != nil {
		return C.CString(err.Error())
	}
	return C.CString("")
}

//export HosTailscaleUpdateUnderlay
func HosTailscaleUpdateUnderlay(netID C.int) *C.char {
	if err := updateTailscaleUnderlay(int(netID)); err != nil {
		return C.CString(err.Error())
	}
	return C.CString("")
}

//export HosTailscaleSetExitNode
func HosTailscaleSetExitNode(stableID *C.char) *C.char {
	if err := setTailscaleExitNode(C.GoString(stableID)); err != nil {
		return C.CString(err.Error())
	}
	return C.CString("")
}

//export HosTailscaleStop
func HosTailscaleStop() {
	stopTailscale()
}

//export HosTailscaleFree
func HosTailscaleFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}

func main() {}
