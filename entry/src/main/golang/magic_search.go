package main

import (
	"net/netip"
	"strings"

	"tailscale.com/net/dns/resolver"
	"tailscale.com/util/dnsname"
)

// HarmonyOS can send an unexpanded single label to the VPN resolver.
// v1.106 only accepts FQDNs there. Never send guessed suffixes upstream.
type harmonyMagicHosts struct {
	resolver.MagicDNSHosts
	searchSuffix func() string
}

func (h harmonyMagicHosts) LookupHost(name dnsname.FQDN) ([]netip.Addr, bool) {
	if name.NumLabels() == 1 {
		if suffix := h.searchSuffix(); suffix != "" {
			qualified, err := dnsname.ToFQDN(string(name) + suffix)
			if err == nil {
				return h.MagicDNSHosts.LookupHost(qualified)
			}
		}
		return nil, false
	}
	return h.MagicDNSHosts.LookupHost(name)
}

func activeMagicSuffix(suffix string, search []string) string {
	if suffix != "" {
		for _, domain := range search {
			if strings.EqualFold(strings.TrimSuffix(domain, "."), suffix) {
				return suffix
			}
		}
	}
	return ""
}
