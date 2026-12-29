# HarmonyOS VPN, routing, and DNS

## Connection sequence

```mermaid
sequenceDiagram
    participant UI as Index.ets
    participant V as TailscaleVpnAbility
    participant H as HarmonyOS VpnConnection
    participant N as Native bridge
    participant G as Go/Tailscale

    UI->>V: startVpnExtensionAbility
    V->>N: getDefaultNetId
    Note over V,N: Capture underlay before VPN creation
    V->>H: create probe VPN (10.200.0.1/32, 100.64.0.0/10)
    H-->>V: TUN fd
    V->>H: protectProcessNet
    V->>N: startTailscale(fd, stateDir, "", netId, hostname)
    N->>G: dup(fd), start LocalBackend/wgengine/netstack
    G-->>V: status JSON with router/DNS generation
    V->>N: detachTailscaleTunFd
    N->>G: pause I/O, wake/drain poll, close duplicate
    V->>H: destroy probe VPN
    V->>H: create VPN with Tailscale addresses/routes/DNS
    H-->>V: replacement TUN fd
    V->>N: replaceTailscaleTunFd
    N->>G: dup(fd), harmonyTUN.ReplaceFD
    V->>H: repeat same generation after 1 second
```

## Why a probe TUN exists

`VpnConnection.create()` requires an address and routes before Tailscale has
logged in and received its `100.x.y.z` address. The extension therefore starts
with `10.200.0.1/32` and `100.64.0.0/10`. Once the Go router/DNS facade publishes
an IPv4-bearing configuration, the extension rebuilds the platform VPN with the
real Tailscale configuration.

HarmonyOS does not allow mutating addresses on an existing `VpnConnection`, so
rebuilding the connection and replacing the Go-side fd is required.

## Reconfiguration generations

`vpnFacade` combines the latest upstream `router.Config` and `dns.OSConfig`.
`ReconfigureVPN()` publishes a snapshot only when either changes and increments
`generation`. ArkTS ignores generations it has already applied.

The extension waits for at least one IPv4 address before replacing the probe
VPN. After applying a generation it repeats the same configuration once after
one second. On the tested PC, destruction of the previous `VpnConnection` can
briefly remove the newly created interface; the delayed rebuild makes
`vpn-tun` durable. Preserve the generation guard and stabilization pass unless
the platform behavior is revalidated.

## TUN fd ownership

- HarmonyOS returns the original fd from `VpnConnection.create()`.
- The C ABI duplicates it before handing it to Go.
- `harmonyTUN` owns the duplicate and closes it before platform reconstruction
  or on shutdown.
- `harmonyTUN.ReplaceFD` accepts ownership of the new duplicate even on error.
- ArkTS destroys the old `VpnConnection`; it must not try to reuse the old fd.

Before every destroy/create, `detachTailscaleTunFd()` pauses packet I/O and
wakes the active TUN `poll`. A condition variable waits until that syscall has
returned, then closes the Go duplicate. Closing a descriptor while the kernel
still holds a reference for `poll` is insufficient. The wake pipe has one
serialized reader, so a second read cannot consume the teardown wakeup.
Detachment does not send `EventDown` or stop wgengine. It remains blocked on the
wake pipe, and writes drop until `ReplaceFD` installs the new descriptor.

This ordering is required on HarmonyOS 7.0.0.111(SP7C00E101R9P2): retaining the
old duplicate until a replacement is available pins `vpn-tun`, causing
`TUNSETIFF` EBUSY (16). Repeated failed creation also repeatedly clears system
DNS caches and interferes with ordinary applications.

`harmonyTUN` deliberately avoids `TUNGETIFF` and Linux TUN configuration ioctls,
which are denied to the application. It implements only packet I/O, MTU 1280,
up/down events, nonblocking operation, and synchronized fd replacement.

The read loop blocks in `poll()` on both the TUN fd and an internal nonblocking
wake pipe. Replacement and close signal the pipe, so idle operation has no
250 ms timeout wakeups. `generation` prevents a read from consuming the wrong
fd after a concurrent replacement. Up to 16 queued packets are drained per
read call to reduce syscall and scheduler overhead during bursts.

With the wireguard-go revision pinned by v1.106.7, each read fills a caller
provided slab and a list of offset/size descriptors. Leave
`tun.ReadPacketSpacing` bytes before, between and after packets. Stop the
batch when the slab cannot fit another full MTU and trailing gap, leaving
the next datagram queued for the next call.

If HarmonyOS invalidates the TUN during suspend, returning that error to
wireguard-go would permanently terminate its read routine. Instead,
`harmonyTUN` records `tunNeedsRecovery`, wakes the status waiter, and blocks the
reader only on the wake pipe. Writes are treated as dropped while invalid so a
busy per-packet error loop cannot form. Installing the next fd clears the flag
and resumes the existing userspace engine.

HarmonyOS does not always report a destroyed VPN fd with `POLLHUP` or an error.
It can report `POLLIN` and then return a successful zero-byte read. That is EOF
and must enter the same recovery wait. The adapter also accepts at most two
consecutive `POLLIN`/`EAGAIN` races; the third marks the generation invalid.
This threshold prevents an OS false-readiness condition from spinning while
tolerating a transient readiness race. There is no sleep or periodic timer in
the normal read path.

An invalid-fd recovery replacement does not schedule the delayed stabilization
pass again. Stabilization belongs to the initial probe-to-assigned-address
transition; recursively applying it during recovery causes every replacement
to destroy its predecessor and can prevent a durable `vpn-tun` from surviving.

## Suspend and physical-network changes

After Go starts, the VPN ability registers a HarmonyOS `NetConnection` for
networks with both `NET_CAPABILITY_INTERNET` and
`NET_CAPABILITY_NOT_VPN`. Filtering out VPN networks is essential: reacting to
`vpn-tun` itself would create a feedback loop.

Availability, loss, capability, and connection-property callbacks are
deduplicated and coalesced for one second. A same-ID `netAvailable` after the
three-second initial priming period is treated as a resume event because
HarmonyOS can reuse a network ID across suspend. On a confirmed transition the
ability:

1. updates `TS_HARMONY_UNDERLAY_NET_ID` through the native bridge;
2. publishes a major upstream netmon event so control, DERP, and magicsock
   discard stale sockets;
3. schedules one coalesced recovery cycle from the latest router/DNS snapshot
   when the underlay is available, followed by the required stabilization
   pass; and
4. cancels reconstruction and stabilization timers while it is unavailable.

This path is callback-driven. Do not add a recurring network probe or a
short-interval suspend watchdog.

## Preventing VPN recursion

Tailscale's control, DERP, and peer transport sockets must use the physical
network rather than re-entering `vpn-tun`.

The implementation uses both platform mechanisms:

1. Capture `OH_NetConn_GetDefaultNet` before creating the VPN.
2. Call `VpnConnection.protectProcessNet()` after each VPN creation.
3. Pass the current network ID to Go through
   `TS_HARMONY_UNDERLAY_NET_ID`.
4. Replace upstream `net/netns/netns_linux.go` at build time with
   `overlays/netns_ohos.go`.
5. Bind every non-loopback Go transport socket with
   `OH_NetConn_BindSocket(fd, underlayNetHandle)`.

The process-level call alone was not sufficient on the tested PC. Removing the
socket overlay causes control/DERP/magicsock traffic to route into the VPN and
eventually disconnect.

## DNS and MagicDNS

Upstream v1.106.7 expects the OS to expand single-label names before the
query reaches its DNS resolver (upstream commit `0a1eb8c4d`). On the API 26
PC the FQDN resolved and the short name failed. The project-owned ipnlocal
overlay exposes the upstream live host index, which `magic_search.go` wraps
before backend startup. It qualifies a single label only when MagicDNS is
enabled and the active VPN search list includes the current tailnet suffix.
Lookups use the live index without additional upstream DNS queries. Misses
continue through normal DNS handling. PTR, FQDN and subdomain behavior stay
with the upstream resolver.

The Go DNS configurator cannot read Linux resolver files after the VPN is
active. `harmony_dns.go` queries the captured physical network using
`OH_NetConn_GetConnectionProperties` and returns those servers from
`vpnFacade.GetBaseConfig()`.

Tailscale's DNS manager then produces the VPN-facing resolver configuration.
HarmonyOS receives its nameservers and search domains through `VpnConfig`.
`SupportsSplitDNS()` currently returns false, so upstream Tailscale/netstack
provides the required DNS proxy behavior.

MagicDNS requires `wgengine/netstack` to be created and started with:

```text
ProcessLocalIPs = false
ProcessSubnets = true
sys.NetstackRouter = true
```

Without netstack, packets reach the quad-100 DNS address but no service answers
them. The symptom is that `ssh user@machine-name` and Tailscale Apps fail while
direct `100.x.y.z` traffic can still work.

## Tailscale Apps / App Connector

Apps depend on both accepted routes and Tailscale DNS. Keep `RouteAll` and
`CorpDNS` enabled. The `tailscale.com/feature/conn25` import registers the
new capability hooks when the tailnet uses them; older control-provided App
Connector DNS routes remain supported.

Large route counts are expected. A tailnet with many Apps domains can produce
more than a thousand host routes. Keep them inside the VPN process and publish
only user-facing status to `Index.ets`.

## Exit nodes

The UI lists peers whose `PeerStatus.ExitNodeOption` is true. Selection sends
the peer's stable node ID to Go, which calls `LocalBackend.EditPrefs` with
`ExitNodeIDSet`. An empty ID disables the exit node.

Default IPv4/IPv6 routes arrive through the normal router snapshot. Disabling
an exit node must restore the App Connector route set, not merely remove all
non-tailnet routes.
