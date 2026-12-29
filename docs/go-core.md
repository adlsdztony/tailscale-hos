# Go core and native bridge

## Layering

```text
ArkTS TailscaleVpnAbility
  -> libhos_tailscale.so (HarmonyOS N-API module)
    -> dlopen(libtailscale_go.so)
      -> exported C ABI in main.go
        -> LocalBackend / wgengine / netstack
```

The C++ library is intentionally small. It validates N-API arguments, loads Go
symbols once, translates Go-owned C strings into ArkTS strings, and releases
them with `HosTailscaleFree`.

## Exported C ABI

| Symbol | Purpose |
| --- | --- |
| `HosTailscaleVersion` | Runtime/architecture diagnostic |
| `HosTailscaleProbeTunFd` | Validate that the fd can be duplicated |
| `HosTailscaleStart` | Duplicate the fd, set underlay ID, and start core |
| `HosTailscaleStatus` | Return current state as JSON |
| `HosTailscaleWaitStatus` | Wait for a status sequence change or watchdog timeout |
| `HosTailscaleDetachTunFd` | Pause I/O, drain the active poll, and release the old duplicate before platform reconstruction |
| `HosTailscaleReplaceTunFd` | Duplicate and install replacement TUN fd |
| `HosTailscaleUpdateUnderlay` | Update socket-binding network ID and publish an upstream major network change |
| `HosTailscaleSetExitNode` | Apply stable exit-node ID |
| `HosTailscaleStop` | Shut down backend, netstack, engine, and netmon |
| `HosTailscaleFree` | Release strings allocated with `C.CString` |

When adding a native operation, update all of these together:

1. Go export in `main.go`.
2. Generated/checked-in `libtailscale_go.h` if the ABI changes.
3. Function pointer and `dlsym` validation in `napi_init.cpp`.
4. N-API property descriptor in `napi_init.cpp`.
5. Type declaration in `cpp/types/libhos_tailscale/Index.d.ts`.
6. ArkTS caller and error handling.

## Backend construction order

The initialization order in `startTailscale` is significant:

1. Wrap the duplicated fd in `harmonyTUN`.
2. Open the persistent `tailscaled.state` store.
3. Build `tsd.System` and the externally driven HarmonyOS network monitor.
4. Create `vpnFacade` for router and DNS callbacks.
5. Create the userspace engine and register it with the system.
6. Create and configure `wgengine/netstack`.
7. Create `LocalBackend`, start netstack, then start the backend.
8. Start interactive login only when no auth key and no node key exist.

Cleanup runs in the reverse dependency order. Do not close the engine before
`LocalBackend.Shutdown()`.

## Status schema

The Go JSON response has two audiences:

- `TailscaleVpnAbility` consumes everything, including `vpn`, `dns`, and
  diagnostics.
- `Index.ets` receives a reduced copy containing backend state, IPs, peers,
  route/DNS preference booleans, exit-node ID, and errors.

If the schema changes, update the ArkTS interfaces in both files. Missing fields
must remain backward-compatible through defaults because status crosses a
process boundary.

The status JSON includes a monotonically increasing `sequence` and a
`tunNeedsRecovery` flag. Upstream IPN notifications, router/DNS facade
generations, and an invalid TUN fd advance the sequence. The N-API bridge
runs the blocking Go wait as asynchronous work, keeping the ArkTS event loop
free. Peer endpoint churn is ignored unless it changes a field shown by the UI.

## Network monitor adaptation

Linux route-netlink monitoring is not available to this application.
`netmon.NewExternal()` and the registered `harmonyInterfaces` getter provide the
minimum underlay view required by upstream components. HarmonyOS
`NetConnection` callbacks call `HosTailscaleUpdateUnderlay`; the injected
overlay publishes an upstream major `ChangeDelta`, causing stale control
connections to close and magicsock/DERP to rebind. The getter discovers a
usable local IPv4 address via a protected UDP dial and exposes a synthetic
`harmony-underlay` interface. No Linux netlink goroutine or time-jump polling
timer is started.

Do not restore the normal Linux netmon without first proving that route-netlink
access works in an ordinary signed HarmonyOS application.

## Go build overlay

`build.ps1` uses Go's overlay mechanism to replace Tailscale's
`netns_linux.go` with the HarmonyOS socket-binding implementation and inject
`netmon/external_ohos.go` and `ipnlocal/magic_hosts_ohos.go`. The upstream `tailscale/` checkout remains
unmodified.

The build also enables `ts_omit_portmapper`; HarmonyOS does not provide the
Linux port-mapping environment expected by that subsystem.

Before cross-compiling, `build.ps1` runs upstream `cmd/mkversion` and injects
the same `longStamp`, `shortStamp`, and Git commit values used by Tailscale's
distribution builds. A checkout at `v1.106.7` must therefore report
`1.106.7-td2641f8fb`, not a plain-`go build` `dev...-dirty` version.

The module has this local replacement:

```text
replace tailscale.com => ../../../../../tailscale
```

Therefore the sibling repository location is part of the build contract.

The v1.106.7 core supplies connector-managed DNS routes through its own
`ExtraDNSRoutes` hook. The diagnostic counts describe the received control
map only. There is no separate public count of the private conn25 routes.
The OHOS netns overlay preserves upstream PeerAPI listener binding separately
from outbound transport binding to the physical network.

## Toolchain constraint

Stock Go 1.26.6 can compile an ARM64 Linux/musl `c-shared` library, but that
library was not safe to load on the tested HarmonyOS runtime. The working
toolchain includes OpenHarmony TLSDESC handling, stack-pointer preservation
around TLS descriptors, and musl `c-shared` loader initialization changes.

Use `build.ps1 -GoCommand <patched-go.exe>`. The repository intentionally
excludes the compiled ARM64 shared library. The full reproducible process and
the exact patch are documented in [patched-go-toolchain.md](patched-go-toolchain.md).
Treat patch, Go core, dependency, or toolchain changes as release-critical.

## Security and logging

`coreLogf` redacts URLs and `tskey-*` values before retaining or printing a
diagnostic. Duplicate messages are suppressed for 30 seconds and routine logs
are capped at 12 per minute; error and state transitions remain visible.
Preserve this behavior. Interactive AuthURLs are one-time secrets:
send them only through the app-scoped event and never add them to release logs,
screenshots, test fixtures, or Git history.
