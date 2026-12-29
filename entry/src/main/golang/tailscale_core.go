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
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/feature/buildfeatures"
	"tailscale.com/feature/conn25"
	"tailscale.com/hostinfo"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/ipn/store"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tsdial"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/dnstype"
	"tailscale.com/types/logger"
	"tailscale.com/types/logid"
	"tailscale.com/types/preftype"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/netstack"
)

type tailscaleRuntime struct {
	backend      *ipnlocal.LocalBackend
	engine       wgengine.Engine
	netMon       *netmon.Monitor
	facade       *vpnFacade
	tun          *harmonyTUN
	netstack     *netstack.Impl
	notifyCancel context.CancelFunc
}

type statusResponse struct {
	Sequence         uint64            `json:"sequence"`
	BackendState     string            `json:"backendState"`
	AuthURL          string            `json:"authURL,omitempty"`
	TailscaleIPs     []string          `json:"tailscaleIPs"`
	Machines         []machineResponse `json:"machines"`
	ExitNodeID       string            `json:"exitNodeID,omitempty"`
	AcceptRoutes     bool              `json:"acceptRoutes"`
	AcceptDNS        bool              `json:"acceptDNS"`
	VPN              vpnSnapshot       `json:"vpn"`
	Error            string            `json:"error,omitempty"`
	Diagnostic       string            `json:"diagnostic,omitempty"`
	DNS              dnsStatusResponse `json:"dns"`
	TunNeedsRecovery bool              `json:"tunNeedsRecovery"`
}

type dnsStatusResponse struct {
	Proxied       bool     `json:"proxied"`
	Domains       []string `json:"domains"`
	RouteCount    int      `json:"routeCount"`
	AppRouteCount int      `json:"appRouteCount"`
	Conn25Enabled bool     `json:"conn25Enabled"`
}

type machineResponse struct {
	ID             string   `json:"id"`
	Name           string   `json:"name"`
	DNSName        string   `json:"dnsName,omitempty"`
	HostName       string   `json:"hostName,omitempty"`
	OS             string   `json:"os,omitempty"`
	IPs            []string `json:"ips"`
	Online         bool     `json:"online"`
	Self           bool     `json:"self"`
	ExitNode       bool     `json:"exitNode"`
	ExitNodeOption bool     `json:"exitNodeOption"`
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

var statusSequence atomic.Uint64

var statusEvents = struct {
	sync.Mutex
	changed chan struct{}
}{changed: make(chan struct{})}

func markStatusChanged() {
	statusSequence.Add(1)
	statusEvents.Lock()
	close(statusEvents.changed)
	statusEvents.changed = make(chan struct{})
	statusEvents.Unlock()
}

func waitTailscaleStatusJSON(after uint64, timeout time.Duration) string {
	if statusSequence.Load() <= after {
		statusEvents.Lock()
		if statusSequence.Load() <= after {
			changed := statusEvents.changed
			statusEvents.Unlock()
			if timeout > 0 {
				timer := time.NewTimer(timeout)
				select {
				case <-changed:
					if !timer.Stop() {
						select {
						case <-timer.C:
						default:
						}
					}
				case <-timer.C:
				}
			} else {
				<-changed
			}
		} else {
			statusEvents.Unlock()
		}
	}
	return tailscaleStatusJSON()
}

var sensitiveLogValue = regexp.MustCompile(`(?i)https?://\S+|tskey-\S+`)

var coreLogState struct {
	sync.Mutex
	lastMessage string
	lastEmit    time.Time
	windowStart time.Time
	windowCount int
}

func coreLogf(format string, args ...any) {
	message := fmt.Sprintf(format, args...)
	lowerMessage := strings.ToLower(message)
	if strings.Contains(lowerMessage, "http://") || strings.Contains(lowerMessage, "https://") ||
		strings.Contains(lowerMessage, "tskey-") {
		message = sensitiveLogValue.ReplaceAllString(message, "<redacted>")
		lowerMessage = strings.ToLower(message)
	}
	now := time.Now()
	important := strings.Contains(lowerMessage, "error") || strings.Contains(lowerMessage, "failed") ||
		strings.Contains(lowerMessage, "fatal") || strings.Contains(lowerMessage, "panic") ||
		strings.Contains(lowerMessage, "login") || strings.Contains(lowerMessage, "state")
	coreLogState.Lock()
	if message == coreLogState.lastMessage && now.Sub(coreLogState.lastEmit) < 30*time.Second {
		coreLogState.Unlock()
		return
	}
	if coreLogState.windowStart.IsZero() || now.Sub(coreLogState.windowStart) >= time.Minute {
		coreLogState.windowStart = now
		coreLogState.windowCount = 0
	}
	if !important && (coreLogState.windowCount >= 12 || now.Sub(coreLogState.lastEmit) < 2*time.Second) {
		coreLogState.Unlock()
		return
	}
	coreLogState.lastMessage = message
	coreLogState.lastEmit = now
	coreLogState.windowCount++
	coreLogState.Unlock()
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

func startTailscale(tunFD int, stateDir, authKey, hostname string) error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime != nil {
		os.NewFile(uintptr(tunFD), "vpn-tun").Close()
		return errors.New("Tailscale core is already running")
	}
	tunDev, err := newHarmonyTUNFromFD(tunFD, func(reason string) {
		coreLogf("TUN fd requires platform recovery: %s", reason)
		markStatusChanged()
	})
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

	if hostname != "" {
		// The mobile kernel hostname is localhost. Supply the user-facing
		// name to upstream before it constructs the first registration.
		hostinfo.SetHostnameFn(func() (string, error) { return hostname, nil })
	}
	logf := logger.Logf(coreLogf)
	stateStore, err := store.New(logf, filepath.Join(stateDir, "tailscaled.state"))
	if err != nil {
		return fmt.Errorf("open Tailscale state: %w", err)
	}

	sys := tsd.NewSystem()
	sys.Set(stateStore)
	netmon.RegisterInterfaceGetter(harmonyInterfaces)
	netMon, err := netmon.NewExternal(sys.Bus.Get(), logf)
	if err != nil {
		return fmt.Errorf("create HarmonyOS network monitor: %w", err)
	}

	facade := newVPNFacade(markStatusChanged)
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
	netstackImpl, err := netstack.Create(
		logf,
		sys.Tun.Get(),
		engine,
		sys.MagicSock.Get(),
		dialer,
		sys.DNSManager.Get(),
		sys.ProxyMapper(),
	)
	if err != nil {
		engine.Close()
		netMon.Close()
		return fmt.Errorf("create Tailscale netstack: %w", err)
	}
	sys.Set(netstackImpl)
	netstackImpl.ProcessLocalIPs = false
	netstackImpl.ProcessSubnets = true
	sys.NetstackRouter.Set(true)
	if wrappedTun, ok := sys.Tun.GetOK(); ok {
		wrappedTun.Start()
	}

	backend, err := ipnlocal.NewLocalBackend(logf, logid.PublicID{}, sys, 0)
	if err != nil {
		netstackImpl.Close()
		engine.Close()
		netMon.Close()
		return fmt.Errorf("start local backend: %w", err)
	}
	backend.SetVarRoot(stateDir)
	sys.DNSManager.Get().Resolver().SetMagicDNSHosts(harmonyMagicHosts{
		MagicDNSHosts: backend.HarmonyMagicHosts(),
		searchSuffix: func() string {
			nm := backend.NetMapNoPeers()
			if nm == nil || !nm.DNS.Proxied {
				return ""
			}
			facade.mu.Lock()
			defer facade.mu.Unlock()
			return activeMagicSuffix(nm.MagicDNSSuffix(), facade.snapshot.SearchPaths)
		},
	})
	if err := netstackImpl.Start(backend); err != nil {
		backend.Shutdown()
		netstackImpl.Close()
		engine.Close()
		netMon.Close()
		return fmt.Errorf("start Tailscale netstack: %w", err)
	}

	prefs := ipn.NewPrefs()
	prefs.WantRunning = true
	prefs.CorpDNS = true
	prefs.RouteAll = true
	prefs.NetfilterMode = preftype.NetfilterOff
	prefs.AutoUpdate.Check = false
	if err := backend.Start(ipn.Options{UpdatePrefs: prefs, AuthKey: authKey}); err != nil {
		backend.Shutdown()
		netstackImpl.Close()
		engine.Close()
		netMon.Close()
		return fmt.Errorf("start Tailscale backend: %w", err)
	}
	notifyCtx, notifyCancel := context.WithCancel(context.Background())
	go backend.WatchNotifications(notifyCtx,
		ipn.NotifyInitialStatus|ipn.NotifyPeerChanges|ipn.NotifyPeerPatches|
			ipn.NotifyInProcessNoDisconnect,
		nil, func(notify *ipn.Notify) bool {
			if statusNotifyRelevant(notify) {
				markStatusChanged()
			}
			return true
		})

	coreState.runtime = &tailscaleRuntime{
		backend:      backend,
		engine:       engine,
		netMon:       netMon,
		facade:       facade,
		tun:          tunDev,
		netstack:     netstackImpl,
		notifyCancel: notifyCancel,
	}
	keepTun = true
	coreState.lastErr = ""
	markStatusChanged()
	if authKey == "" && !backend.StatusWithoutPeers().HaveNodeKey {
		go func() {
			if err := backend.StartLoginInteractive(context.Background()); err != nil {
				log.Printf("interactive login failed: %v", err)
			}
		}()
	}
	return nil
}

func statusNotifyRelevant(notify *ipn.Notify) bool {
	if notify.ErrMessage != nil || notify.LoginFinished != nil || notify.State != nil ||
		notify.Prefs != nil || notify.SelfChange != nil || notify.InitialStatus != nil ||
		len(notify.PeersChanged) > 0 || len(notify.PeersRemoved) > 0 ||
		notify.BrowseToURL != nil {
		return true
	}
	for _, patch := range notify.PeerChangedPatch {
		if patch != nil && patch.Online != nil {
			return true
		}
	}
	return false
}

func detachTailscaleTun() error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime == nil {
		return errors.New("Tailscale core is not running")
	}
	return coreState.runtime.tun.DetachFD()
}

func replaceTailscaleTun(tunFD int) error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime == nil {
		os.NewFile(uintptr(tunFD), "vpn-tun").Close()
		return errors.New("Tailscale core is not running")
	}
	if err := coreState.runtime.tun.ReplaceFD(tunFD); err != nil {
		return err
	}
	markStatusChanged()
	return nil
}

func harmonyInterfaces() ([]netmon.Interface, error) {
	netID, err := strconv.Atoi(os.Getenv(harmonyUnderlayNetIDEnv))
	if err != nil || netID < 0 {
		return nil, nil
	}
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

func updateTailscaleUnderlay(netID int) error {
	if netID < -1 {
		return fmt.Errorf("invalid HarmonyOS underlay network ID %d", netID)
	}
	if err := os.Setenv(harmonyUnderlayNetIDEnv, strconv.Itoa(netID)); err != nil {
		return fmt.Errorf("update HarmonyOS underlay network: %w", err)
	}

	coreState.Lock()
	runtime := coreState.runtime
	coreState.Unlock()
	if runtime == nil {
		return errors.New("Tailscale core is not running")
	}
	if err := netmon.InjectExternalMajorEvent(runtime.netMon); err != nil {
		return fmt.Errorf("publish HarmonyOS underlay change: %w", err)
	}
	markStatusChanged()
	return nil
}

func tailscaleStatusJSON() string {
	sequence := statusSequence.Load()
	coreState.Lock()
	defer coreState.Unlock()
	response := statusResponse{
		Sequence:     sequence,
		BackendState: "Stopped",
		TailscaleIPs: []string{},
		Machines:     []machineResponse{},
		Error:        coreState.lastErr,
		Diagnostic:   latestDiagnostic(),
	}
	if coreState.runtime != nil {
		status := coreState.runtime.backend.Status()
		response.TunNeedsRecovery = coreState.runtime.tun.NeedsRecovery()
		response.BackendState = status.BackendState
		response.AuthURL = status.AuthURL
		for _, address := range status.TailscaleIPs {
			response.TailscaleIPs = append(response.TailscaleIPs, address.String())
		}
		if prefs := coreState.runtime.backend.Prefs(); prefs.Valid() {
			response.AcceptRoutes = prefs.RouteAll()
			response.AcceptDNS = prefs.CorpDNS()
			response.ExitNodeID = string(prefs.ExitNodeID())
		}
		if status.Self != nil {
			response.Machines = append(response.Machines, machineStatus(status.Self, true))
		}
		for _, peer := range status.Peer {
			response.Machines = append(response.Machines, machineStatus(peer, false))
		}
		sort.Slice(response.Machines, func(i, j int) bool {
			if response.Machines[i].Self != response.Machines[j].Self {
				return response.Machines[i].Self
			}
			return strings.ToLower(response.Machines[i].Name) < strings.ToLower(response.Machines[j].Name)
		})
		response.VPN = coreState.runtime.facade.Snapshot()
		response.DNS = dnsStatus(coreState.runtime.backend)
	}
	data, err := json.Marshal(response)
	if err != nil {
		return `{"backendState":"Error","error":"failed to encode status"}`
	}
	return string(data)
}

func dnsStatus(backend *ipnlocal.LocalBackend) dnsStatusResponse {
	response := dnsStatusResponse{
		Domains:       []string{},
		Conn25Enabled: buildfeatures.HasConn25,
	}
	nm := backend.NetMapNoPeers()
	if nm == nil {
		return response
	}
	response.Proxied = nm.DNS.Proxied
	response.Domains = append(response.Domains, nm.DNS.Domains...)
	response.RouteCount = len(nm.DNS.Routes)
	for _, resolvers := range nm.DNS.Routes {
		if isAppResolverSet(resolvers) {
			response.AppRouteCount++
		}
	}
	// Since 1.106, conn25 supplies extra routes via its private ExtraDNSRoutes
	// hook. Only report counts actually present in the control-plane map.
	return response
}

func isAppResolverSet(resolvers []*dnstype.Resolver) bool {
	for _, resolver := range resolvers {
		if resolver != nil && (strings.HasPrefix(resolver.Addr, "http://") ||
			strings.HasPrefix(resolver.Addr, conn25.DNSAddrScheme+":")) {
			return true
		}
	}
	return false
}

func machineStatus(peer *ipnstate.PeerStatus, self bool) machineResponse {
	dnsName := strings.TrimSuffix(peer.DNSName, ".")
	name := peer.HostName
	if name == "" {
		name = dnsName
		if dot := strings.IndexByte(name, '.'); dot > 0 {
			name = name[:dot]
		}
	}
	if name == "" {
		name = string(peer.ID)
	}
	machine := machineResponse{
		ID:             string(peer.ID),
		Name:           name,
		DNSName:        dnsName,
		HostName:       peer.HostName,
		OS:             peer.OS,
		IPs:            make([]string, 0, len(peer.TailscaleIPs)),
		Online:         peer.Online,
		Self:           self,
		ExitNode:       peer.ExitNode,
		ExitNodeOption: peer.ExitNodeOption,
	}
	for _, address := range peer.TailscaleIPs {
		machine.IPs = append(machine.IPs, address.String())
	}
	return machine
}

func setTailscaleExitNode(stableID string) error {
	coreState.Lock()
	defer coreState.Unlock()
	if coreState.runtime == nil {
		return errors.New("Tailscale core is not running")
	}
	_, err := coreState.runtime.backend.EditPrefs(&ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			ExitNodeID: tailcfg.StableNodeID(stableID),
		},
		ExitNodeIDSet: true,
	})
	if err != nil {
		coreState.lastErr = err.Error()
		return err
	}
	coreState.lastErr = ""
	markStatusChanged()
	return nil
}

func stopTailscale() {
	coreState.Lock()
	runtime := coreState.runtime
	coreState.runtime = nil
	coreState.Unlock()
	if runtime == nil {
		markStatusChanged()
		return
	}
	if runtime.notifyCancel != nil {
		runtime.notifyCancel()
	}
	markStatusChanged()
	runtime.backend.Shutdown()
	runtime.netstack.Close()
	runtime.engine.Close()
	runtime.netMon.Close()
}
