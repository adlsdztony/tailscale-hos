# Build, deployment, and release

## Supported environment

- Windows
- DevEco Studio with HarmonyOS SDK and Native SDK API 26
- Physical HarmonyOS PC/2in1 in developer mode
- ARM64 (`arm64-v8a`)
- Sibling upstream `tailscale/` checkout at stable tag `v1.102.2`
  (`eb67e5dcbe145d63e1128b9b4b630f8a82da101f`)
- HarmonyOS-compatible patched Go 1.26.6

## Workspace layout

```text
harmonyos-tailscale-workspace/
|-- tailscale/
`-- hos_tailscale/
```

`hos_tailscale/` is the DevEco application. Do not generate a replacement
project or copy platform changes into the upstream Tailscale checkout.

## Signing

The committed `build-profile.json5` deliberately contains no certificate,
profile, keystore path, or password. Configure signing locally in DevEco Studio.

For a machine-local backup, use `build-profile.local-signing.json5`. The name is
ignored by Git. Keep the committed `build-profile.json5` unsigned and copy only
the required signing values into it for a local signed build.

Never commit generated signing material. A developer-signed HAP may be limited
to devices registered in its profile. Production distribution requires a
separate production certificate/profile and should not reuse the beta signing
material.

## Build the Go library

A clean checkout does not contain `libtailscale_go.so`. First build the patched
toolchain by following [patched-go-toolchain.md](patched-go-toolchain.md), then
build the library:

```powershell
$env:GOCACHE = 'C:\path\to\dedicated\go-build-cache'
& '.\entry\src\main\golang\build.ps1' `
  -GoCommand 'C:\path\to\patched-go\bin\go.exe'
```

Output:

```text
entry/libs/arm64-v8a/libtailscale_go.so
entry/libs/arm64-v8a/libtailscale_go.h
```

The script derives version stamps from the sibling Tailscale checkout. For the
required stable pin, its final line must identify
`Tailscale 1.102.2-teb67e5dcb`. Treat a `dev` version in device HostInfo logs as
a release blocker.

The Go binary embeds VCS metadata, so a rebuild with unchanged Go sources can
still change its hash after a Git commit. The `.so` is ignored and must never be
committed; GitHub Releases distribute the packaged HAP instead.

## Build the HAP

```powershell
$env:DEVECO_SDK_HOME = 'C:\Program Files\Huawei\DevEco Studio\sdk'
$env:JAVA_HOME = 'C:\Program Files\Huawei\DevEco Studio\jbr'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"

& 'C:\Program Files\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat' `
  assembleHap --mode module -p product=default -p module=entry@default `
  -p buildMode=release --no-daemon
```

With local signing configured, the expected artifact is:

```text
entry/build/default/outputs/default/entry-default-signed.hap
```

The current release mode disables ArkTS obfuscation. Enabling it later requires
rules that preserve N-API names, common-event schemas, ability entry points, and
reflection-sensitive platform bindings.

## Install and launch

Before replacing an installed HAP, disconnect the VPN and wait for the VPN
extension process to exit. Installing over an active extension can leave stale
system VPN state.

```powershell
$hdc = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc list targets
& $hdc install -r '.\entry\build\default\outputs\default\entry-default-signed.hap'
& $hdc shell aa start -a EntryAbility -b com.tailscale.hos
```

Launching `EntryAbility` starts the VPN automatically. If the node is not yet
authenticated, the browser login flow opens after the VPN extension publishes
its authentication URL.

## Release checklist

1. Confirm `git status --short` is empty.
2. Confirm no signing paths/passwords, auth keys, or AuthURLs are tracked or in
   the history being pushed.
3. Rebuild Go only when required; otherwise use the reviewed binary.
4. Build with `buildMode=release` and inspect all warnings.
5. Install on the physical API 26 ARM64 PC.
6. Complete the regression matrix in `maintenance.md`.
7. Compute and publish SHA-256 for the exact uploaded HAP.
8. State whether the asset is developer-signed or production-signed.
9. Tag beta versions as `vMAJOR.MINOR.PATCH-beta.N`.
10. Verify the public repository and Release asset after upload.

## Versioning

The beta tag and the `AppScope/app.json5` application version should be updated
together for future releases. A tag can identify packaging iterations, but a
new installable product version must increment `versionCode` monotonically.
