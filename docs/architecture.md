# System architecture

## Design goal

The application is a thin HarmonyOS platform adapter around the upstream
Tailscale networking implementation. HarmonyOS owns the system VPN interface;
the Go core owns Tailscale control, encrypted transport, packet processing,
DERP, magicsock, and WireGuard behavior.

Do not reimplement the Tailscale protocol in ArkTS or C++.

## Component view

```mermaid
flowchart TB
    User["User / HarmonyOS terminal"]
    UI["EntryAbility + Index.ets"]
    VPN["TailscaleVpnAbility"]
    Platform["VpnConnection / vpn-tun"]
    NAPI["libhos_tailscale.so\nN-API + dlopen bridge"]
    Go["libtailscale_go.so"]
    Backend["LocalBackend + wgengine + netstack"]
    TS["Tailscale control / DERP / peers"]
    Underlay["Captured physical network"]
    NetEvents["HarmonyOS non-VPN network callbacks"]

    User --> UI
    User --> Platform
    UI -->|start/stop VPN extension| VPN
    UI <-->|app-scoped common events| VPN
    VPN -->|create/destroy/configure| Platform
    VPN -->|N-API calls and JSON status| NAPI
    NAPI -->|C ABI and duplicated TUN fd| Go
    Go --> Backend
    Backend <-->|packet I/O| Platform
    Backend <-->|bound transport sockets| Underlay
    Underlay <--> TS
    NetEvents -->|available / lost / properties| VPN
    VPN -->|major network-change event| Backend
```

## Runtime processes

On the tested PC the application has two relevant process lifetimes:

- The UI process owns `EntryAbility`, the ArkUI page, and the system status bar
  item. Closing the title-bar hides this ability; it does not stop the VPN.
- The VPN extension process owns `TailscaleVpnAbility`, `VpnConnection`, the
  N-API module, and the Go runtime. It remains active while the system VPN is
  connected.

There is no timer whose purpose is to keep the application alive. The status
bar item and system-managed VPN extension define the lifetime. Status and VPN
configuration changes wake ArkTS through a blocking native status wait; a
300-second timeout is only a recovery watchdog and does not publish unchanged
state to the UI.

## Startup and window lifecycle

`Index.aboutToAppear()` first subscribes to the authentication and status
events, then calls `startVpnExtensionAbility()`. This ordering matters: starting
the VPN before subscribing can lose a fast authentication URL or initial state
event. The same path runs for every application launch, so no manual Connect
action is required.

HarmonyOS owns the sign-in startup policy. The UI opens the system page with an
explicit Want for `com.huawei.hmos.settings.MainAbility` and URI
`pc_app_setup_settings`; it does not request the system-only
`ohos.permission.MANAGE_APP_BOOT` permission. When HarmonyOS launches the app
with `LaunchReason.AUTO_STARTUP`, `EntryAbility` registers the status bar item,
loads the normal page, starts the VPN, and then hides the main window.

Light and dark colors are semantic resources under `resources/base/element`
and `resources/dark/element`. Keep UI colors in those resources so the system
color mode can be followed without rebuilding the page.

## Ownership boundaries

| Owner | Responsibilities | Must not own |
| --- | --- | --- |
| `EntryAbility` | Window lifecycle, startup launch handling, tray registration, hide/show | VPN or Go state |
| `Index.ets` | Rendering, auto-connect, settings link, copy actions, connect/disconnect, exit-node command | Full route arrays or TUN fd |
| `TailscaleVpnAbility` | Platform VPN, underlay monitoring, Go lifecycle, config reconciliation | Tailscale protocol logic |
| C++ N-API bridge | Type conversion, dynamic symbol loading, C string release | Long-lived network state |
| Go core | Tailscale backend, engine, netstack, peer/control state | HarmonyOS UI/window APIs |
| `vpnFacade` | Convert upstream router/DNS callbacks to snapshots | Direct HarmonyOS API calls |
| `harmonyTUN` | Packet reads/writes and fd replacement | Interface address/route setup |

## Control and status flow

Three app-scoped common events connect the UI and VPN processes:

| Event | Direction | Payload |
| --- | --- | --- |
| `com.tailscale.hos.AUTH_URL` | VPN to UI | One-time browser login URL |
| `com.tailscale.hos.STATUS` | VPN to UI | Reduced JSON status and machine list |
| `com.tailscale.hos.SET_EXIT_NODE` | UI to VPN | Stable node ID, or empty to disable |

The Go backend notification watcher and `vpnFacade` increment a status sequence
when user-visible state or platform VPN configuration changes.
`HosTailscaleWaitStatus` blocks a native worker until that sequence advances or
the watchdog expires. The full Go status contains the VPN route/DNS snapshot.
Before publishing to the UI, ArkTS creates a reduced, deduplicated
`PublishedStatus`; route arrays can contain thousands of App Connector host
routes and would exceed common-event payload limits.

## Persistent state

`LocalBackend` stores state at:

```text
<VpnExtensionAbility filesDir>/tailscale/tailscaled.state
```

This preserves the node key and login across VPN restarts. The file must remain
private to the application. Auth keys and interactive login URLs must never be
logged or committed.

## Important upstream components

- `ipnlocal.LocalBackend`: control-plane state and preferences.
- `wgengine.NewUserspaceEngine`: userspace WireGuard and packet engine.
- `magicsock` and DERP: obtained through the upstream engine/system wiring.
- `wgengine/netstack`: MagicDNS and App Connector packet handling.
- `appc` and the blank `feature/conn25` import: Tailscale Apps capability paths.
- `tsdial.Dialer`: outbound control and peer transport dialing.

`WantRunning`, `CorpDNS`, and `RouteAll` are enabled. `NetfilterMode` is off
because routing is applied by HarmonyOS `VpnConnection`, not Linux netfilter.
