package main

import (
	"net/netip"
	"sync"

	"tailscale.com/net/dns"
	"tailscale.com/wgengine/router"
)

type vpnSnapshot struct {
	Generation uint64   `json:"generation"`
	Addresses  []string `json:"addresses"`
	Routes     []string `json:"routes"`
}

type vpnFacade struct {
	mu        sync.Mutex
	routerCfg *router.Config
	dnsCfg    *dns.OSConfig
	published *router.Config
	snapshot  vpnSnapshot
}

func (v *vpnFacade) Up() error { return nil }

func (v *vpnFacade) Set(cfg *router.Config) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.routerCfg = cfg.Clone()
	return nil
}

func (v *vpnFacade) SetDNS(cfg dns.OSConfig) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.dnsCfg = &cfg
	return nil
}

func (v *vpnFacade) SupportsSplitDNS() bool { return false }

func (v *vpnFacade) GetBaseConfig() (dns.OSConfig, error) {
	return dns.OSConfig{}, dns.ErrGetBaseConfigNotSupported
}

func (v *vpnFacade) Close() error {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.routerCfg = nil
	v.dnsCfg = nil
	v.publishLocked()
	return nil
}

func (v *vpnFacade) ReconfigureVPN() error {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.publishLocked()
	return nil
}

func (v *vpnFacade) publishLocked() {
	if v.published.Equal(v.routerCfg) {
		return
	}
	v.published = v.routerCfg.Clone()
	v.snapshot.Generation++
	v.snapshot.Addresses = prefixesToStrings(nil)
	v.snapshot.Routes = prefixesToStrings(nil)
	if v.routerCfg != nil {
		v.snapshot.Addresses = prefixesToStrings(v.routerCfg.LocalAddrs)
		v.snapshot.Routes = prefixesToStrings(v.routerCfg.Routes)
	}
}

func (v *vpnFacade) Snapshot() vpnSnapshot {
	v.mu.Lock()
	defer v.mu.Unlock()
	return vpnSnapshot{
		Generation: v.snapshot.Generation,
		Addresses:  append([]string(nil), v.snapshot.Addresses...),
		Routes:     append([]string(nil), v.snapshot.Routes...),
	}
}

func prefixesToStrings(prefixes []netip.Prefix) []string {
	result := make([]string, 0, len(prefixes))
	for _, prefix := range prefixes {
		result = append(result, prefix.String())
	}
	return result
}

var (
	_ router.Router      = (*vpnFacade)(nil)
	_ dns.OSConfigurator = (*vpnFacade)(nil)
)
