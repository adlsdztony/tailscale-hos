# Maintainer documentation

These documents describe the current implementation, its platform constraints,
and the verification procedure used on the physical HarmonyOS PC. Keep them in
sync with behavior-changing code changes.

## Reading order

1. [System architecture](architecture.md) explains process ownership, component
   boundaries, and cross-language data flow.
2. [HarmonyOS VPN, routing, and DNS](vpn-and-routing.md) explains TUN creation,
   underlay bypass, route publication, MagicDNS, Apps, and exit nodes.
3. [Go core and native bridge](go-core.md) explains the C ABI, N-API bridge,
   upstream Tailscale components, Go build overlay, and fd ownership.
4. [Power and stability](power-and-stability.md) documents the P0 requirements,
   event-driven design, estimates, and physical-device measurements.
5. [Patched Go 1.27.5 toolchain](patched-go-toolchain.md) provides the complete
   download, patch, bootstrap, cross-build, and verification procedure.
6. [Build, deployment, and release](build-and-release.md) contains reproducible
   commands and signing/release constraints.
7. [Maintenance and troubleshooting](maintenance.md) lists invariants, log tags,
   failure signatures, and the regression test matrix.
8. [Phone preview](phone.md) covers phone signing, login recovery, the native
   layout and how to verify traffic from a regular application.

## Source of truth

The code remains the source of truth. Important entry points are:

| Area | Entry point |
| --- | --- |
| Window and status bar | `entry/src/main/ets/entryability/EntryAbility.ets` |
| UI and user commands | `entry/src/main/ets/pages/Index.ets` |
| System VPN lifecycle | `entry/src/main/ets/tailscalevpnability/TailscaleVpnAbility.ets` |
| ArkTS to native bridge | `entry/src/main/cpp/napi_init.cpp` |
| Exported Go ABI | `entry/src/main/golang/main.go` |
| Tailscale backend | `entry/src/main/golang/tailscale_core.go` |
| TUN adapter | `entry/src/main/golang/harmony_tun.go` |
| Router/DNS facade | `entry/src/main/golang/vpn_facade.go` |
| Underlay DNS | `entry/src/main/golang/harmony_dns.go` |
| Socket bypass overlay | `entry/src/main/golang/overlays/netns_ohos.go` |

## Scope of this beta

Implemented: interactive login, tailnet traffic, peer listing, MagicDNS,
Tailscale Apps/App Connector routing, exit-node use, and status-bar lifecycle.

Not implemented: Taildrop, Funnel, subnet-route advertisement, exit-node
serving, auto-update, and production distribution signing.
