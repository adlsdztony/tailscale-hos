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
| `HosTailscaleReplaceTunFd` | Duplicate and install replacement TUN fd |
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
3. Build `tsd.System` and static network monitor.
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

## Network monitor adaptation

Linux route-netlink monitoring is not available to this application.
`netmon.NewStatic()` and the registered `harmonyInterfaces` getter provide the
minimum underlay view required by upstream components. The getter discovers a
usable local IPv4 address via a protected UDP dial and exposes a synthetic
`harmony-underlay` interface.

Do not restore the normal Linux netmon without first proving that route-netlink
access works in an ordinary signed HarmonyOS application.

## Go build overlay

`build.ps1` uses Go's overlay mechanism to replace only Tailscale's
`netns_linux.go` with the HarmonyOS socket-binding implementation. The upstream
`tailscale/` checkout remains unmodified.

The build also enables `ts_omit_portmapper`; HarmonyOS does not provide the
Linux port-mapping environment expected by that subsystem.

The module has this local replacement:

```text
replace tailscale.com => ../../../../../tailscale
```

Therefore the sibling repository location is part of the build contract.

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
diagnostic. Preserve this behavior. Interactive AuthURLs are one-time secrets:
send them only through the app-scoped event and never add them to release logs,
screenshots, test fixtures, or Git history.
