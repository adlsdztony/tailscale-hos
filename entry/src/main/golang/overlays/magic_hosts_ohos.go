// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

package ipnlocal

import "tailscale.com/net/dns/resolver"

// HarmonyMagicHosts exposes the live upstream host index for the OHOS
// search-domain adapter. Keep PTR, subdomain and address selection upstream.
func (b *LocalBackend) HarmonyMagicHosts() resolver.MagicDNSHosts {
	return magicDNSHosts{b}
}
