package main

import (
	"net/netip"
	"sync"

	"tailscale.com/net/dns"
	"tailscale.com/wgengine/router"
)

type vpnSnapshot struct {
	Generation  uint64   `json:"generation"`
	Addresses   []string `json:"addresses"`
	Routes      []string `json:"routes"`
	DNSServers  []string `json:"dnsServers"`
	SearchPaths []string `json:"searchDomains"`
}

type vpnFacade struct {
	mu           sync.Mutex
	onChange     func()
	routerCfg    *router.Config
	dnsCfg       *dns.OSConfig
	published    *router.Config
	publishedDNS *dns.OSConfig
	snapshot     vpnSnapshot
}

func newVPNFacade(onChange func()) *vpnFacade {
	return &vpnFacade{onChange: onChange}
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
	return harmonyDNSBaseConfig()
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
	if v.published.Equal(v.routerCfg) && dnsConfigsEqual(v.publishedDNS, v.dnsCfg) {
		return
	}
	v.published = v.routerCfg.Clone()
	v.publishedDNS = cloneDNSConfig(v.dnsCfg)
	v.snapshot.Generation++
	v.snapshot.Addresses = prefixesToStrings(nil)
	v.snapshot.Routes = prefixesToStrings(nil)
	v.snapshot.DNSServers = nil
	v.snapshot.SearchPaths = nil
	if v.routerCfg != nil {
		v.snapshot.Addresses = prefixesToStrings(v.routerCfg.LocalAddrs)
		v.snapshot.Routes = prefixesToStrings(v.routerCfg.Routes)
	}
	if v.dnsCfg != nil {
		for _, server := range v.dnsCfg.Nameservers {
			v.snapshot.DNSServers = append(v.snapshot.DNSServers, server.String())
		}
		for _, domain := range v.dnsCfg.SearchDomains {
			v.snapshot.SearchPaths = append(v.snapshot.SearchPaths, domain.WithoutTrailingDot())
		}
	}
	if v.onChange != nil {
		v.onChange()
	}
}

func (v *vpnFacade) Snapshot() vpnSnapshot {
	v.mu.Lock()
	defer v.mu.Unlock()
	return vpnSnapshot{
		Generation:  v.snapshot.Generation,
		Addresses:   append([]string(nil), v.snapshot.Addresses...),
		Routes:      append([]string(nil), v.snapshot.Routes...),
		DNSServers:  append([]string(nil), v.snapshot.DNSServers...),
		SearchPaths: append([]string(nil), v.snapshot.SearchPaths...),
	}
}

func dnsConfigsEqual(a, b *dns.OSConfig) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return a.Equal(*b)
}

func cloneDNSConfig(cfg *dns.OSConfig) *dns.OSConfig {
	if cfg == nil {
		return nil
	}
	clone := *cfg
	clone.Hosts = append([]*dns.HostEntry(nil), cfg.Hosts...)
	clone.Nameservers = append([]netip.Addr(nil), cfg.Nameservers...)
	clone.SearchDomains = append(clone.SearchDomains[:0:0], cfg.SearchDomains...)
	clone.MatchDomains = append(clone.MatchDomains[:0:0], cfg.MatchDomains...)
	return &clone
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
