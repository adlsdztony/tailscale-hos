package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"sync"

	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/store"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tsdial"
	"tailscale.com/tsd"
	"tailscale.com/types/logger"
	"tailscale.com/types/logid"
	"tailscale.com/types/preftype"
	"tailscale.com/wgengine"
)

type tailscaleRuntime struct {
	backend *ipnlocal.LocalBackend
	engine  wgengine.Engine
	netMon  *netmon.Monitor
	facade  *vpnFacade
	tun     *harmonyTUN
}

type statusResponse struct {
	BackendState string      `json:"backendState"`
	AuthURL      string      `json:"authURL,omitempty"`
	TailscaleIPs []string    `json:"tailscaleIPs"`
	VPN          vpnSnapshot `json:"vpn"`
	Error        string      `json:"error,omitempty"`
	Diagnostic   string      `json:"diagnostic,omitempty"`
}

var coreState struct {
	sync.Mutex
	runtime *tailscaleRuntime
	lastErr string
}

var diagnosticState struct {
	sync.Mutex
	latest string
}

var sensitiveLogValue = regexp.MustCompile(`(?i)https?://\S+|tskey-\S+`)

func coreLogf(format string, args ...any) {
	message := sensitiveLogValue.ReplaceAllString(fmt.Sprintf(format, args...), "<redacted>")
	diagnosticState.Lock()
	diagnosticState.latest = message
	diagnosticState.Unlock()
	log.Print(message)
}

func latestDiagnostic() string {
	diagnosticState.Lock()
	defer diagnosticState.Unlock()
	return diagnosticState.latest
}

func startTailscale(tunFD int, stateDir, authKey string) error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime != nil {
		os.NewFile(uintptr(tunFD), "vpn-tun").Close()
		return errors.New("Tailscale core is already running")
	}
	tunDev, err := newHarmonyTUNFromFD(tunFD)
	if err != nil {
		return err
	}
	keepTun := false
	defer func() {
		if !keepTun {
			tunDev.Close()
		}
	}()

	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return fmt.Errorf("create state directory: %w", err)
	}

	logf := logger.Logf(coreLogf)
	stateStore, err := store.New(logf, filepath.Join(stateDir, "tailscaled.state"))
	if err != nil {
		return fmt.Errorf("open Tailscale state: %w", err)
	}

	sys := tsd.NewSystem()
	sys.Set(stateStore)
	netmon.RegisterInterfaceGetter(harmonyInterfaces)
	netMon := netmon.NewStatic()

	facade := new(vpnFacade)
	dialer := &tsdial.Dialer{Logf: logf}
	engine, err := wgengine.NewUserspaceEngine(logf, wgengine.Config{
		Tun:            tunDev,
		Router:         facade,
		DNS:            facade,
		ReconfigureVPN: facade.ReconfigureVPN,
		Dialer:         dialer,
		SetSubsystem:   sys.Set,
		NetMon:         netMon,
		HealthTracker:  sys.HealthTracker.Get(),
		Metrics:        sys.UserMetricsRegistry(),
		EventBus:       sys.Bus.Get(),
		DERPAppName:    "tailscale-harmonyos",
	})
	if err != nil {
		netMon.Close()
		return fmt.Errorf("start userspace engine: %w", err)
	}
	sys.Set(engine)
	if wrappedTun, ok := sys.Tun.GetOK(); ok {
		wrappedTun.Start()
	}

	backend, err := ipnlocal.NewLocalBackend(logf, logid.PublicID{}, sys, 0)
	if err != nil {
		engine.Close()
		netMon.Close()
		return fmt.Errorf("start local backend: %w", err)
	}
	backend.SetVarRoot(stateDir)

	prefs := ipn.NewPrefs()
	prefs.WantRunning = true
	prefs.CorpDNS = false
	prefs.RouteAll = false
	prefs.NetfilterMode = preftype.NetfilterOff
	prefs.AutoUpdate.Check = false
	if err := backend.Start(ipn.Options{UpdatePrefs: prefs, AuthKey: authKey}); err != nil {
		backend.Shutdown()
		engine.Close()
		netMon.Close()
		return fmt.Errorf("start Tailscale backend: %w", err)
	}

	coreState.runtime = &tailscaleRuntime{
		backend: backend,
		engine:  engine,
		netMon:  netMon,
		facade:  facade,
		tun:     tunDev,
	}
	keepTun = true
	coreState.lastErr = ""
	if authKey == "" && !backend.StatusWithoutPeers().HaveNodeKey {
		go func() {
			if err := backend.StartLoginInteractive(context.Background()); err != nil {
				log.Printf("interactive login failed: %v", err)
			}
		}()
	}
	return nil
}

func replaceTailscaleTun(tunFD int) error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime == nil {
		os.NewFile(uintptr(tunFD), "vpn-tun").Close()
		return errors.New("Tailscale core is not running")
	}
	return coreState.runtime.tun.ReplaceFD(tunFD)
}

func harmonyInterfaces() ([]netmon.Interface, error) {
	ip := net.IPv4(192, 0, 2, 1)
	if conn, err := net.Dial("udp4", "1.1.1.1:53"); err == nil {
		if local, ok := conn.LocalAddr().(*net.UDPAddr); ok && local.IP != nil {
			ip = local.IP
		}
		conn.Close()
	}
	return []netmon.Interface{{
		Interface: &net.Interface{
			Index: 1,
			MTU:   1500,
			Name:  "harmony-underlay",
			Flags: net.FlagUp,
		},
		AltAddrs: []net.Addr{&net.IPNet{IP: ip, Mask: net.CIDRMask(24, 32)}},
	}}, nil
}

func tailscaleStatusJSON() string {
	coreState.Lock()
	defer coreState.Unlock()
	response := statusResponse{
		BackendState: "Stopped",
		TailscaleIPs: []string{},
		Error:        coreState.lastErr,
		Diagnostic:   latestDiagnostic(),
	}
	if coreState.runtime != nil {
		status := coreState.runtime.backend.StatusWithoutPeers()
		response.BackendState = status.BackendState
		response.AuthURL = status.AuthURL
		for _, address := range status.TailscaleIPs {
			response.TailscaleIPs = append(response.TailscaleIPs, address.String())
		}
		response.VPN = coreState.runtime.facade.Snapshot()
	}
	data, err := json.Marshal(response)
	if err != nil {
		return `{"backendState":"Error","error":"failed to encode status"}`
	}
	return string(data)
}

func stopTailscale() {
	coreState.Lock()
	runtime := coreState.runtime
	coreState.runtime = nil
	coreState.Unlock()
	if runtime == nil {
		return
	}
	runtime.backend.Shutdown()
	runtime.engine.Close()
	runtime.netMon.Close()
}
