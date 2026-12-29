# Patched Go 1.27.5 toolchain

## Why this patch exists

Tailscale HOS builds the Go core as an ARM64 `c-shared` library and loads it
inside a HarmonyOS application process. HarmonyOS uses an OpenHarmony musl
userspace, while Go does not currently expose HarmonyOS as a supported `GOOS`.

Stock Go 1.26.6 could emit a Linux/ARM64 shared library, but that library did not
initialize or execute safely when loaded on the tested HarmonyOS PC. The patch
contains three narrowly scoped compatibility changes:

1. Add ARM64 General Dynamic TLS/TLSDESC assembler and external-linker
   relocations for Linux `c-shared` builds.
2. Preserve the ARM64 link register, stack frame area, thread pointer, and TLS
   descriptor result across the TLSDESC resolver sequence.
3. Initialize arguments and environment correctly when a Go shared library is
   loaded by OpenHarmony musl without the normal executable `argv` layout.

For the v1.106.7 upgrade, the previous 1.26.6 patch was ported to Go 1.27.5.
The ARM64 assembler now uses case 109 for vector comparisons. The GD sequence
uses case 111, and the RelocType string table was regenerated against the new
Go sources. Use a separate toolchain directory and build cache. Keep the older
patch for reproducing beta.3 only.

The patch is tied to official Go `go1.27.5` at commit:

```text
f5502b774a978526436e7e00b1ddcdd37467d183
```

Patch file:

```text
patches/go1.27.5-ohos.patch
SHA-256: D9B8046098ABA4F92C7643351C1B76483226EA241560821A40EA4C35E67F4112
```

The patch includes Go source code and is distributed under the Go project
license in [`patches/GO-LICENSE`](../patches/GO-LICENSE).

## Prerequisites

- Windows PowerShell
- Git
- An existing Go bootstrap installation. The verified build used stock Go
  1.26.6 at `C:\Program Files\Go`.
- DevEco Studio with HarmonyOS Native SDK API 26.
- This repository and a sibling `tailscale/` checkout.

The commands below assume PowerShell is opened at the `hos_tailscale` root.

## 1. Download the exact Go source

```powershell
$repoRoot = (Resolve-Path '.').Path
$workspaceRoot = Split-Path -Parent $repoRoot
$toolchainsRoot = Join-Path $workspaceRoot 'toolchains'
$goRoot = Join-Path $toolchainsRoot 'go1.27.5-ohos'
$expectedGoCommit = 'f5502b774a978526436e7e00b1ddcdd37467d183'

New-Item -ItemType Directory -Force -Path $toolchainsRoot | Out-Null
git clone https://go.googlesource.com/go $goRoot
git -C $goRoot checkout --detach go1.27.5

$actualGoCommit = (git -C $goRoot rev-parse HEAD).Trim()
if ($actualGoCommit -ne $expectedGoCommit) {
  throw "Unexpected Go source commit: $actualGoCommit"
}
```

If `go.googlesource.com` is unavailable, the official GitHub mirror can be used:

```powershell
git clone https://github.com/golang/go.git $goRoot
```

Do not apply this patch to a different Go version. Rebase and revalidate it
instead.

## 2. Check and apply the patch

```powershell
$patchPath = (Resolve-Path '.\patches\go1.27.5-ohos.patch').Path

git -C $goRoot apply --check $patchPath
git -C $goRoot apply $patchPath
git -C $goRoot diff --check
git -C $goRoot status --short
```

Expected result: 17 modified files and two new files. The new files are:

```text
src/runtime/cgo/callbacks_musl_linux.go
src/runtime/cgo/gcc_musl_linux.c
```

To verify the patch itself before building:

```powershell
$patchHash = (Get-FileHash -Algorithm SHA256 $patchPath).Hash
if ($patchHash -ne 'D9B8046098ABA4F92C7643351C1B76483226EA241560821A40EA4C35E67F4112') {
  throw "Unexpected patch hash: $patchHash"
}
```

## 3. Bootstrap the patched host toolchain

```powershell
$env:GOROOT_BOOTSTRAP = 'C:\Program Files\Go'

Push-Location (Join-Path $goRoot 'src')
try {
  & '.\make.bat'
  if ($LASTEXITCODE -ne 0) {
    throw "Go make.bat failed with exit code $LASTEXITCODE"
  }
} finally {
  Pop-Location
}
```

Verify the resulting host toolchain:

```powershell
$patchedGo = Join-Path $goRoot 'bin\go.exe'
& $patchedGo version
& $patchedGo env GOROOT GOVERSION GOHOSTOS GOHOSTARCH
```

Expected essentials:

```text
go version go1.27.5 windows/amd64
GOROOT=<your go1.27.5-ohos directory>
GOVERSION=go1.27.5
GOHOSTOS=windows
GOHOSTARCH=amd64
```

## 4. Check out the tested Tailscale revision

The Go module uses a local replacement and expects `tailscale/` beside
`hos_tailscale/`. The tested stable upstream release is `v1.106.7`, at:

```text
d2641f8fb86254fe12d145ff57e6846603ef0257
```

```powershell
$tailscaleRoot = Join-Path $workspaceRoot 'tailscale'
git clone https://github.com/tailscale/tailscale.git $tailscaleRoot
git -C $tailscaleRoot fetch origin tag v1.106.7
git -C $tailscaleRoot checkout --detach v1.106.7
```

When the sibling repository already exists, verify it instead of overwriting it:

```powershell
git -C $tailscaleRoot rev-parse HEAD
git -C $tailscaleRoot describe --tags --exact-match
git -C $tailscaleRoot status --short
```

Expected revision and tag:

```text
d2641f8fb86254fe12d145ff57e6846603ef0257
v1.106.7
```

## 5. Build the ARM64 HarmonyOS shared library

`build.ps1` configures `GOOS=linux`, `GOARCH=arm64`, cgo, the HarmonyOS clang
target/sysroot, `-buildmode=c-shared`, `-trimpath`, and the project netns,
netmon and MagicDNS overlays. `GOOS=linux` is intentional because upstream Go has no HarmonyOS port;
the compiler and linker target is `aarch64-linux-ohos`.

```powershell
$nativeSdk = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\native'
$goCache = Join-Path $workspaceRoot 'caches\go1.27.5-ohos'
$env:GOCACHE = $goCache

& '.\entry\src\main\golang\build.ps1' `
  -NativeSdk $nativeSdk `
  -GoCommand $patchedGo

if ($LASTEXITCODE -ne 0) {
  throw "Tailscale Go core build failed with exit code $LASTEXITCODE"
}
```

Output:

```text
entry/libs/arm64-v8a/libtailscale_go.so
```

The output is intentionally ignored by Git. Confirm this before committing:

```powershell
git check-ignore -v entry/libs/arm64-v8a/libtailscale_go.so
git status --short
```

## 6. Verify the shared library

Inspect Go build metadata:

```powershell
$soPath = '.\entry\libs\arm64-v8a\libtailscale_go.so'
& $patchedGo version -m $soPath
```

The output must include:

```text
go1.27.5
path com.tailscale.hos/native
build -buildmode=c-shared
build -tags=ts_omit_portmapper
build GOARCH=arm64
build GOOS=linux
```

Inspect the ELF and dynamic dependencies with the HarmonyOS LLVM tools:

```powershell
$llvmBin = Join-Path $nativeSdk 'llvm\bin'
$readelf = Join-Path $llvmBin 'llvm-readelf.exe'
$nm = Join-Path $llvmBin 'llvm-nm.exe'

& $readelf -h $soPath | Select-String 'Class:|Type:|Machine:'
& $readelf -d $soPath | Select-String 'SONAME|NEEDED'
& $nm -D --defined-only $soPath | Select-String 'HosTailscale'
```

Expected ELF properties:

```text
Class:   ELF64
Type:    DYN (Shared object file)
Machine: AArch64
SONAME:  libtailscale_go.so
NEEDED:  libnet_connection.so
NEEDED:  libc.so
```

Verify all required C ABI exports:

```powershell
$requiredSymbols = @(
  'HosTailscaleDetachTunFd',
  'HosTailscaleFree',
  'HosTailscaleProbeTunFd',
  'HosTailscaleReplaceTunFd',
  'HosTailscaleSetExitNode',
  'HosTailscaleStart',
  'HosTailscaleStatus',
  'HosTailscaleWaitStatus',
  'HosTailscaleUpdateUnderlay',
  'HosTailscaleStop',
  'HosTailscaleVersion'
)
$definedSymbols = (& $nm -D --defined-only $soPath) -join "`n"
foreach ($symbol in $requiredSymbols) {
  if ($definedSymbols -notmatch "(?m)\sT\s+$symbol$") {
    throw "Missing Go ABI symbol: $symbol"
  }
}
```

## 7. Build and verify the HAP

Configure signing locally in DevEco Studio, then:

```powershell
$env:DEVECO_SDK_HOME = 'C:\Program Files\Huawei\DevEco Studio\sdk'
$env:JAVA_HOME = 'C:\Program Files\Huawei\DevEco Studio\jbr'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"

& 'C:\Program Files\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat' `
  assembleHap --mode module -p product=default -p module=entry@default `
  -p buildMode=release --no-daemon
```

Install only after disconnecting an existing VPN extension:

```powershell
$hdc = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
$hap = '.\entry\build\default\outputs\default\entry-default-signed.hap'

& $hdc list targets
& $hdc install -r $hap
& $hdc shell aa start -a EntryAbility -b com.tailscale.hos
& $hdc shell ps -ef | Select-String 'com.tailscale.hos'
```

After launching the app and completing browser login if requested, verify
runtime loading, the platform TUN, and tailnet traffic:

```powershell
& $hdc shell hilog -x -T TailscaleNative
& $hdc shell hilog -x -T TailscaleVPN
& $hdc shell ifconfig vpn-tun
& $hdc shell ping -c 2 -W 2 100.66.66.45
```

Required signals:

- `TailscaleNative` reports the Go bridge loaded and core start succeeded.
- `vpn-tun` has the assigned Tailscale address and expected route configuration.
- Tailnet IP traffic works.
- `ssh user@machine-name` validates MagicDNS.
- A configured Tailscale Apps domain validates App Connector routing.

Never include AuthURLs, auth keys, node state, or signing material in captured
logs.

## Maintaining the patch

For a new Go release:

1. Create a clean checkout of the new tag.
2. Reapply each logical change; do not blindly force the old patch.
3. Run Go's relevant assembler, linker, runtime, and cgo tests.
4. Bootstrap the host toolchain from clean source.
5. Rebuild the project shared library with a fresh `GOCACHE`.
6. Repeat ELF, ABI, HAP, and physical-device verification.
7. Rename the patch to match the exact Go version and update its commit/hash in
   this document.

To regenerate this patch from a modified Go checkout, make the two new files
visible to `git diff`, write the patch, then remove the intent-to-add entries:

```powershell
git -C $goRoot add --intent-to-add -- `
  src/runtime/cgo/callbacks_musl_linux.go `
  src/runtime/cgo/gcc_musl_linux.c

git -C $goRoot diff --no-ext-diff --full-index --binary `
  --src-prefix=a/ --dst-prefix=b/ `
  --output=(Join-Path $repoRoot 'patches\go1.27.5-ohos.patch') -- .

git -C $goRoot reset -- `
  src/runtime/cgo/callbacks_musl_linux.go `
  src/runtime/cgo/gcc_musl_linux.c
```

Always repeat `git apply --check` against an untouched official checkout after
regenerating the patch.
