param(
  [string]$NativeSdk = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\native',
  [string]$GoCommand = 'go'
)

$ErrorActionPreference = 'Stop'

$llvmBin = Join-Path $NativeSdk 'llvm\bin'
$clang = Join-Path $llvmBin 'clang.exe'
$shortNativeSdk = (& cmd.exe /d /c "for %I in (`"$NativeSdk`") do @echo %~sI").Trim()
$sysroot = Join-Path $shortNativeSdk 'sysroot'
$outputDir = Join-Path $PSScriptRoot '..\..\..\libs\arm64-v8a'
$output = Join-Path $outputDir 'libtailscale_go.so'
$tailscaleNetnsLinux = [System.IO.Path]::GetFullPath(
  (Join-Path $PSScriptRoot '..\..\..\..\..\tailscale\net\netns\netns_linux.go'))
$harmonyNetns = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'overlays\netns_ohos.go'))
$tailscaleRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $tailscaleNetnsLinux))
$tailscaleExternalNetmon = [System.IO.Path]::GetFullPath(
  (Join-Path $tailscaleRoot 'net\netmon\external_ohos.go'))
$harmonyExternalNetmon = [System.IO.Path]::GetFullPath(
  (Join-Path $PSScriptRoot 'overlays\netmon_external_ohos.go'))

if (-not (Test-Path -LiteralPath $clang)) {
  throw "HarmonyOS clang was not found at $clang"
}
if (-not (Test-Path -LiteralPath $tailscaleNetnsLinux) -or
    -not (Test-Path -LiteralPath $harmonyNetns) -or
    -not (Test-Path -LiteralPath $harmonyExternalNetmon)) {
  throw 'The Tailscale source tree or HarmonyOS netns overlay is missing'
}

$hostGoOS = (& $GoCommand env GOHOSTOS).Trim()
$hostGoArch = (& $GoCommand env GOHOSTARCH).Trim()
$env:GOOS = $hostGoOS
$env:GOARCH = $hostGoArch
$env:CGO_ENABLED = '0'
$versionOutput = & $GoCommand -C $tailscaleRoot run ./cmd/mkversion
if ($LASTEXITCODE -ne 0) {
  throw "Tailscale version detection failed with exit code $LASTEXITCODE"
}
$versionValues = @{}
foreach ($line in $versionOutput) {
  if ($line -match '^VERSION_(SHORT|LONG|GIT_HASH)="([^"]+)"$') {
    $versionValues[$Matches[1]] = $Matches[2]
  }
}
foreach ($requiredVersion in @('SHORT', 'LONG', 'GIT_HASH')) {
  if (-not $versionValues.ContainsKey($requiredVersion)) {
    throw "Tailscale version detection did not return VERSION_$requiredVersion"
  }
}
$versionLdflags = @(
  "-X tailscale.com/version.longStamp=$($versionValues['LONG'])"
  "-X tailscale.com/version.shortStamp=$($versionValues['SHORT'])"
  "-X tailscale.com/version.gitCommitStamp=$($versionValues['GIT_HASH'])"
) -join ' '

New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

$env:Path = "$llvmBin;$env:Path"
$env:CC = 'clang'
$env:CXX = 'clang++'
$env:GOOS = 'linux'
$env:GOARCH = 'arm64'
$env:CGO_ENABLED = '1'
$env:CGO_CFLAGS = "--target=aarch64-linux-ohos --sysroot=$sysroot -fPIC -D__MUSL__"
$env:CGO_LDFLAGS = "--target=aarch64-linux-ohos --sysroot=$sysroot -Wl,--gc-sections -Wl,-soname,libtailscale_go.so"
$env:CGO_LDFLAGS_ALLOW = '.*'

$overlayFile = [System.IO.Path]::GetTempFileName()
$overlayJson = @{ Replace = @{
    $tailscaleNetnsLinux = $harmonyNetns
    $tailscaleExternalNetmon = $harmonyExternalNetmon
  } } | ConvertTo-Json -Depth 3
[System.IO.File]::WriteAllText($overlayFile, $overlayJson, [System.Text.UTF8Encoding]::new($false))
try {
  & $GoCommand -C $PSScriptRoot build -overlay $overlayFile -trimpath -tags ts_omit_portmapper `
    -ldflags $versionLdflags -buildmode=c-shared -o $output .
  if ($LASTEXITCODE -ne 0) {
    throw "Go build failed with exit code $LASTEXITCODE"
  }
} finally {
  Remove-Item -LiteralPath $overlayFile -Force
}

Write-Host "Built Tailscale $($versionValues['LONG']) at $output"
