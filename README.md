# Tailscale HOS

An experimental, unofficial native Tailscale client for HarmonyOS PC. It uses
HarmonyOS `VpnExtensionAbility` / `VpnConnection` for the system TUN interface
and embeds the upstream Tailscale Go networking core.

## Current beta

- Browser-based Tailscale login
- Tailnet IPv4 address and peer list
- Copy peer names and IP addresses
- MagicDNS and Tailscale Apps / App Connector routing
- Exit-node selection
- Automatic connection whenever the application starts
- Direct link to HarmonyOS application startup management
- System status bar icon with hide-to-tray behavior
- System light and dark color modes
- Event-driven, low-wakeup background operation
- ARM64 HarmonyOS PC support

The current `v1.0.0-beta.2` build was tested on a physical ARM64 HarmonyOS PC
running API 26 with the official Tailscale `v1.102.2` core.
Traffic remains connected after the main window is closed, and the system
status bar item can restore or exit the application.

## Install

The beta HAP is developer-signed. The target HarmonyOS PC must be in developer
mode and accepted by the signing profile.

```powershell
hdc install -r .\tailscale-hos-v1.0.0-beta.2-arm64.hap
```

Open **Tailscale HOS**. The VPN starts automatically; complete login in the
browser when the saved Tailscale state is not already authenticated. To launch
it at sign-in, use **Launch at startup** in the app and add **Tailscale HOS** in
HarmonyOS application startup management.

## Build

The expected workspace layout is:

```text
harmonyos-tailscale-workspace/
|-- tailscale/
`-- hos_tailscale/
```

Requirements:

- Windows and DevEco Studio
- HarmonyOS SDK / Native SDK API 26
- ARM64 target
- A sibling checkout of upstream Tailscale pinned to stable tag `v1.102.2`
  (`eb67e5dcbe145d63e1128b9b4b630f8a82da101f`)
- A HarmonyOS-compatible patched Go 1.26.6 toolchain for building the Go shared
  library

The repository does not include a prebuilt `libtailscale_go.so`. Apply
[`patches/go1.26.6-ohos.patch`](patches/go1.26.6-ohos.patch) to the official Go
1.26.6 source, build the patched toolchain, and then build the shared library.
See the complete [patched Go toolchain guide](docs/patched-go-toolchain.md).

Configure application signing locally in DevEco Studio. Machine-specific
certificates, profiles, paths, and passwords must not be committed.

Build the HAP after the Go library is available:

```powershell
$env:DEVECO_SDK_HOME = 'C:\Program Files\Huawei\DevEco Studio\sdk'
$env:JAVA_HOME = 'C:\Program Files\Huawei\DevEco Studio\jbr'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"

& 'C:\Program Files\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat' `
  assembleHap --mode module -p product=default -p module=entry@default `
  -p buildMode=release --no-daemon
```

## Documentation

Maintainer documentation is organized under [`docs/`](docs/README.md):

- [System architecture](docs/architecture.md)
- [HarmonyOS VPN, routing, and DNS](docs/vpn-and-routing.md)
- [Go core and native bridge](docs/go-core.md)
- [Power and stability](docs/power-and-stability.md)
- [Patched Go 1.26.6 toolchain](docs/patched-go-toolchain.md)
- [Build, deployment, and release](docs/build-and-release.md)
- [Maintenance and troubleshooting](docs/maintenance.md)

## Scope

This beta does not implement Taildrop, Funnel, subnet-route advertisement,
auto-update, or exit-node serving. It is intended for testing on HarmonyOS PC,
not for production deployment.

## Upstream

The networking implementation comes from the open-source
[Tailscale](https://github.com/tailscale/tailscale) project. Tailscale is a
trademark of Tailscale Inc. This project is not affiliated with or endorsed by
Tailscale Inc. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
