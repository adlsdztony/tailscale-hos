# Maintenance and troubleshooting

## Invariants

Low power consumption and stability are P0 requirements. A regression in
either blocks release even when the happy-path connection still works.

Treat these as regression-sensitive:

1. Capture the default underlay network before creating `VpnConnection`.
2. Call `protectProcessNet()` after every `VpnConnection.create()`.
3. Bind Go transport sockets to the captured underlay network.
4. Duplicate each TUN fd before Go assumes ownership.
5. Keep `harmonyTUN` free of denied Linux ioctls and route-netlink calls.
6. Apply router and DNS snapshots as one generation.
7. Preserve the delayed one-second stabilization rebuild.
8. Keep `RouteAll`, `CorpDNS`, and netstack enabled for Apps/MagicDNS.
9. Never publish full route snapshots through common events.
10. Never log auth keys or interactive AuthURLs.
11. Keep status propagation event-driven; do not restore periodic UI polling.
12. Keep TUN reads blocking on the wake pipe rather than a timeout.
13. Queue newer VPN generations during a rebuild and retry failures with
    bounded exponential backoff.
14. Monitor only Internet-capable non-VPN underlays and inject upstream netmon
    changes from platform callbacks; never poll Linux route netlink.
15. Keep wireguard-go alive across an invalid TUN fd and pause platform VPN
    retries while the physical underlay is offline.
16. Treat a successful zero-byte TUN read as EOF and keep empty-read readiness
    bounded. Never return `(0, nil)` repeatedly from the adapter.
17. Clear `pendingTunRecovery` only after `ReplaceFD` succeeds; preserve a new
    recovery request that arrives during reconstruction.

## Log tags

| Tag | Layer | Typical failures |
| --- | --- | --- |
| `TailscaleTray` | UI ability/status bar | registration, hide/show |
| `TailscaleVPN` | VPN extension | TUN create/rebuild, status parsing |
| `TailscaleNative` | N-API/C++ | `dlopen`, missing symbols, bad arguments |
| Go standard log | Go core | control, DERP, DNS, backend diagnostics |

Useful commands:

```powershell
$hdc = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc shell ifconfig vpn-tun
& $hdc shell hilog -x -T TailscaleVPN
& $hdc shell hilog -x -T TailscaleNative
& $hdc shell hilog -x -T TailscaleTray
& $hdc shell ps -ef | Select-String 'com.tailscale.hos'
```

## Failure guide

### Backend is Running but `vpn-tun` is missing

Likely cause: the previous `VpnConnection.destroy()` cleanup removed the
replacement interface. Check that the same-generation stabilization rebuild
runs one second later and that it is not canceled by a newer generation.

### Direct `100.x.y.z` works, names do not

Check `dns.proxied`, DNS routes, and that netstack was created, registered, and
started. Verify HarmonyOS VPN DNS points at the configuration published by the
Go DNS manager. Do not replace MagicDNS with an ad-hoc resolver.

### Exit node works, but Apps fail after disabling it

Check that `ExitNodeIDSet` is true when clearing the ID, `RouteAll` remains
enabled, and the next router generation still contains App Connector host
routes. Compare route counts before enabling, while enabled, and after
disabling the exit node.

### Login browser does not open

Check `AUTH_URL` event subscription before starting the VPN, `AuthURL` changes
in Go status, and `UIAbilityContext.openLink`. Do not print the URL while
debugging; log only whether it was present/published.

### Tailscale control or DERP disconnects after VPN starts

Check the captured network ID, `protectProcessNet`, and the Go netns overlay.
The strongest signal is an `OH_NetConn_BindSocket` error. Verify the overlay
replaced the correct upstream `netns_linux.go` path during the Go build.

### Resume shows Running but traffic does not recover

Check for `Physical underlay changed` and a following same-generation VPN TUN
configuration. Verify the `NetConnection` request includes both INTERNET and
NOT_VPN capabilities, `HosTailscaleUpdateUnderlay` is present in the generated
Go ABI, and the external netmon overlay was applied. If the core status reports
`tunNeedsRecovery`, the old fd must remain blocked rather than returning an
error to wireguard-go, and ArkTS must install a replacement fd.

### Intermittent background high power

Capture CPU ticks, context switches, and tag-filtered logs while the window is
hidden. Repeating `Physical underlay changed`, TUN reconstruction, status JSON,
or socket-bind errors indicate an event or retry loop. Metadata callbacks must
be signature-deduplicated, network changes coalesced, status waiting left
blocking for 300 seconds, and VPN retry timers canceled while offline.

If `vpn-tun` is absent while the VPN process consumes a full core, profile the
process before restarting it. Samples in `syscall.RawSyscall6` called by
`harmonyTUN.Read` indicate a stale fd returning immediate readiness. Confirm a
zero-byte read becomes EOF, `tunNeedsRecovery` advances status once per fd
generation, and the reader blocks on the wake pipe until replacement. Remote
`tailscale ping` can still work in this state because TSMP does not prove the
HarmonyOS TUN data path is present.

### HAP install fails while VPN is connected

Disconnect through the app, wait for `com.tailscale.hos:vpn` to exit, then
install again. Avoid force-installing repeatedly over an active system VPN.

### HAP install fails on a different PC

The developer signing profile may not include that device. Re-sign locally in
DevEco Studio or use a production distribution profile. Do not add signing
material to Git to solve this.

## Regression matrix

Run on a physical HarmonyOS PC after networking changes:

| Test | Expected result |
| --- | --- |
| Start app | Main window and status bar icon appear; VPN connects automatically |
| Open Launch at startup | System application startup management opens directly |
| System auto-start launch | Window stays hidden; tray and VPN remain active |
| Light/dark system mode | Text, surfaces, and dividers remain legible |
| First launch with no saved state | Browser login opens once |
| Complete login | `Running` and a `100.x.y.z` address appear |
| Tailnet IPv4 ping | No packet loss beyond normal network variance |
| `ssh user@100.x.y.z` | TCP/SSH connection succeeds |
| `ssh user@machine-name` | MagicDNS resolves and SSH succeeds |
| Configured Apps domain | Resolves through Tailscale and connects |
| Select exit node | Default traffic uses selected peer |
| Disable exit node | Apps routes still work |
| Copy machine name/IP | Correct text reaches system pasteboard |
| Close title-bar | Window hides; VPN and traffic continue |
| Left-click tray | Main window is restored |
| Tray right-click Exit | UI and VPN processes terminate |
| Reopen application | State is retained; reconnect starts automatically |
| Suspend and resume with network retained | PIDs remain stable; TUN and traffic recover without reconnecting manually |
| Resume after Wi-Fi/network-ID change | Underlay is rebound, one coalesced recovery plus stabilization runs, MagicDNS and Apps reconnect |
| Destroyed/stale TUN fd | CPU stays near idle while waiting; same process rebuilds `vpn-tun` and local traffic resumes |
| 60-second tray-only idle sample | No recurring state spam; UI and VPN CPU remain near idle |

For an Apps regression, record route count and DNS diagnostic fields rather
than copying the full route list into logs or common events.

## Updating upstream Tailscale

1. Start from the current stable pin, `v1.102.2` at
   `eb67e5dcbe145d63e1128b9b4b630f8a82da101f`, and record the old and new
   upstream tag and commit IDs.
2. Review mobile-platform and `netns` interface changes.
3. Reapply the overlay only through `build.ps1`; do not edit the sibling repo.
4. Rebuild with the patched Go toolchain.
5. Verify C ABI symbols and `dlopen` on device before testing networking.
6. Run the complete regression matrix, with special attention to DNS/Apps and
   underlay socket protection.
7. Update `THIRD_PARTY_NOTICES.md` if licensing changes.

## Adding a feature

Prefer upstream interfaces. Platform-specific changes should remain in ArkTS,
the N-API bridge, `harmonyTUN`, `vpnFacade`, or the build overlay. Add a new
abstraction only when the upstream contract cannot represent the HarmonyOS
behavior.

Keep new UI-to-VPN commands small and explicit. For large or sensitive state,
use an internal API designed for size/privacy rather than common-event payloads.
