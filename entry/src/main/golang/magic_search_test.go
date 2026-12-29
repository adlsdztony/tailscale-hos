package main

import (
	"net/netip"
	"testing"

	"tailscale.com/util/dnsname"
)

type testMagicHosts map[dnsname.FQDN]netip.Addr

func (m testMagicHosts) LookupHost(name dnsname.FQDN) ([]netip.Addr, bool) {
	if addr, ok := m[name]; ok {
		return []netip.Addr{addr}, true
	}
	return nil, false
}
func (testMagicHosts) LookupPTR(netip.Addr) (dnsname.FQDN, bool) { return "", false }
func (testMagicHosts) SubdomainHost(dnsname.FQDN) bool           { return false }

func TestMagicSearchFollowsActiveTailnet(t *testing.T) {
	ip := netip.MustParseAddr("100.64.1.2")
	hosts := testMagicHosts{"laptop.home.ts.net.": ip}
	search := []string{"corp.example", "HOME.TS.NET."}
	suffix := "home.ts.net"
	h := harmonyMagicHosts{hosts, func() string { return activeMagicSuffix(suffix, search) }}
	for _, name := range []dnsname.FQDN{"laptop.", "laptop.home.ts.net."} {
		if ips, ok := h.LookupHost(name); !ok || len(ips) != 1 || ips[0] != ip {
			t.Fatalf("missing peer %q: %v", name, ips)
		}
	}
	for _, name := range []dnsname.FQDN{"unknown.", "laptop.corp.example.", "."} {
		if _, ok := h.LookupHost(name); ok {
			t.Fatalf("unexpected search match for %q", name)
		}
	}
	suffix = "other.ts.net"
	if _, ok := h.LookupHost("laptop."); ok {
		t.Fatal("used stale search domain after profile switch")
	}
	suffix, search = "home.ts.net", nil
	if _, ok := h.LookupHost("laptop."); ok {
		t.Fatal("accepted a short name without a configured search domain")
	}
	if _, ok := h.LookupHost("laptop.home.ts.net."); !ok {
		t.Fatal("FQDN lookup lost when short-name search was disabled")
	}
}
