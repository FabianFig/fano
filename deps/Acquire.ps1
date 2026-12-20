param(
    [switch]$Download,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root

function Get-Sha256Hex([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead((Resolve-Path $Path))
    try {
        return [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '')
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

$manifest = (Get-Content 'deps/dependencies.json' -Raw | ConvertFrom-Json).dependencies

# 1. Zig 0.17.1 toolchain
$zigExe = $manifest.zig.exe_path
if (-not (Test-Path $zigExe)) {
    if ($VerifyOnly -or -not $Download) {
        throw "Missing Zig toolchain ($zigExe). Run .\deps\Acquire.ps1 -Download"
    }
    Write-Output 'Acquiring Zig 0.17.1 via experiments/A1/Acquire.ps1 -Download ...'
    & powershell -NoProfile -ExecutionPolicy Bypass -File 'experiments/A1/Acquire.ps1' -Download
    if ($LASTEXITCODE -ne 0) { throw 'Zig acquisition failed' }
}
$zigHash = Get-Sha256Hex $zigExe
if ($zigHash -ne $manifest.zig.exe_sha256) {
    throw "Zig digest mismatch: got $zigHash expected $($manifest.zig.exe_sha256)"
}
Write-Output "[OK] zig $($manifest.zig.version): $zigExe"

# 2. libghostty-vt 1.1.0 prebuilt Windows x64 bundle
$ghosttyDll = $manifest.libghostty_vt.dll_path
if (-not (Test-Path $ghosttyDll)) {
    if ($VerifyOnly -or -not $Download) {
        throw "Missing libghostty-vt ($ghosttyDll). Run .\deps\Acquire.ps1 -Download"
    }
    Write-Output 'Acquiring libghostty-vt 1.1.0 via experiments/A0/Verify.ps1 -Download ...'
    & powershell -NoProfile -ExecutionPolicy Bypass -File 'experiments/A0/Verify.ps1' -Download
    if ($LASTEXITCODE -ne 0) { throw 'libghostty-vt acquisition failed' }
}
$dllHash = Get-Sha256Hex $ghosttyDll
if ($dllHash -ne $manifest.libghostty_vt.dll_sha256) {
    throw "ghostty-vt.dll digest mismatch: got $dllHash expected $($manifest.libghostty_vt.dll_sha256)"
}
Write-Output "[OK] libghostty-vt $($manifest.libghostty_vt.version): $ghosttyDll"

# 3. Vendored cktan/tomlc17 (MIT, commit 93f6a3eedeaeba594cd6b8831222e1e036823142)
foreach ($prop in $manifest.tomlc17.files.PSObject.Properties) {
    $meta = $prop.Value
    $targetPath = $meta.path
    if (-not (Test-Path $targetPath)) {
        if ($VerifyOnly -or -not $Download) {
            throw "Missing tomlc17 file ($targetPath). Run .\deps\Acquire.ps1 -Download"
        }
        $parent = Split-Path -Parent $targetPath
        New-Item -ItemType Directory -Force $parent | Out-Null
        Write-Output "Fetching $($meta.url) -> $targetPath ..."
        Invoke-WebRequest -Uri $meta.url -OutFile $targetPath
    }
    $actual = Get-Sha256Hex $targetPath
    if ($actual -ne $meta.sha256) {
        throw "tomlc17 SHA-256 mismatch for ${targetPath}: got $actual expected $($meta.sha256)"
    }
    Write-Output "[OK] tomlc17/$($prop.Name): $targetPath"
}

Write-Output 'All required pinned dependencies verified cleanly.'
