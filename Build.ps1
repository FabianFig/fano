param(
    [ValidateSet('All', 'ReleaseFast', 'ReleaseSafe', 'Debug')]
    [string]$Optimize = 'All',
    [switch]$SkipTests,
    [switch]$Graphics,
    [switch]$Release,
    [string]$SourceId = 'unrecorded'
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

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
$zig = (Resolve-Path $manifest.zig.exe_path).Path
if ((Get-Sha256Hex $zig) -ne $manifest.zig.exe_sha256) {
    throw "Zig digest mismatch for $zig"
}

$ghosttyDll = (Resolve-Path $manifest.libghostty_vt.dll_path).Path
if ((Get-Sha256Hex $ghosttyDll) -ne $manifest.libghostty_vt.dll_sha256) {
    throw "ghostty-vt.dll digest mismatch"
}

foreach ($entry in $manifest.tomlc17.files.PSObject.Properties) {
    $p = (Resolve-Path $entry.Value.path).Path
    if ((Get-Sha256Hex $p) -ne $entry.Value.sha256) {
        throw "tomlc17 digest mismatch for $p"
    }
}

# Zig delegates Windows resource compilation to the SDK's rc.exe. Discover it
# from PATH or an installed Windows Kits directory without changing machine
# configuration; the directory is added only to the child build environment.
$rcCommand = Get-Command rc.exe -ErrorAction SilentlyContinue
$rcPath = if ($rcCommand) { $rcCommand.Source } else { $null }
if (-not $rcPath) {
    $kitRoots = @()
    if (${env:ProgramFiles(x86)}) { $kitRoots += Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin' }
    if ($env:ProgramFiles) { $kitRoots += Join-Path $env:ProgramFiles 'Windows Kits/10/bin' }
    foreach ($kitRoot in $kitRoots) {
        if (-not (Test-Path -LiteralPath $kitRoot)) { continue }
        $rcPath = Get-ChildItem -LiteralPath $kitRoot -Directory | Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending |
            ForEach-Object { Join-Path $_.FullName 'x64/rc.exe' } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if ($rcPath) { break }
    }
}
if (-not $rcPath) { throw 'Windows SDK Resource Compiler rc.exe was not found on PATH or under Windows Kits/10/bin.' }
$rcDirectory = Split-Path -Parent $rcPath

$env:ZIG_GLOBAL_CACHE_DIR = (New-Item -ItemType Directory -Force 'cache/global').FullName
$env:ZIG_LOCAL_CACHE_DIR = (New-Item -ItemType Directory -Force 'cache/local').FullName

$targets = if ($Optimize -eq 'All') {
    @(
        @{ Name = 'Debug'; Dir = 'build/debug' },
        @{ Name = 'ReleaseSafe'; Dir = 'build/release-safe' },
        @{ Name = 'ReleaseFast'; Dir = 'build/release-fast' }
    )
} else {
    $dirName = switch ($Optimize) {
        'Debug' { 'build/debug' }
        'ReleaseSafe' { 'build/release-safe' }
        'ReleaseFast' { 'build/release-fast' }
    }
    @(@{ Name = $Optimize; Dir = $dirName })
}

foreach ($t in $targets) {
    if ($Graphics) {
        $t.Dir = Join-Path 'build/candidate' (Split-Path $t.Dir -Leaf)
    }
    Write-Output "=== Building $($t.Name) -> $($t.Dir) ==="
    $graphicsOption = if ($Graphics) { '-Dgraphics=true' } else { '-Dgraphics=false' }
    $releaseOption = if ($Release) { '-Drelease=true' } else { '-Drelease=false' }
    $oldPath = $env:PATH
    try {
        if ($oldPath -notlike "*$rcDirectory*") { $env:PATH = "$rcDirectory;$oldPath" }
        & $zig build $graphicsOption $releaseOption "-Dsource-id=$SourceId" "-Doptimize=$($t.Name)" -p $t.Dir
    } finally { $env:PATH = $oldPath }
    if ($LASTEXITCODE -ne 0) {
        throw "zig build -Doptimize=$($t.Name) failed"
    }
    $exeName = if ($Graphics) { 'fano-gfx.exe' } else { 'fano.exe' }
    $binExe = Join-Path $t.Dir "bin/$exeName"
    $binVerify = Join-Path $t.Dir 'bin/verify_gfx_disabled.exe'
    Write-Output ("Built {0} ({1} bytes, SHA-256 {2})" -f $binExe, (Get-Item $binExe).Length, (Get-Sha256Hex $binExe))

    & $binVerify
    if ($LASTEXITCODE -ne 0) {
        throw "verify_gfx_disabled.exe failed for $($t.Name)"
    }
}

if (-not $SkipTests) {
    Write-Output '=== Running zig build test ==='
    & $zig build test -p 'build/release-safe'
    if ($LASTEXITCODE -ne 0) {
        throw 'zig build test failed'
    }
    if ($Graphics) {
        & $zig build test-graphics -Doptimize=ReleaseSafe
        if ($LASTEXITCODE -ne 0) {
            throw 'zig build test-graphics failed'
        }
    }
}

Write-Output 'Build completed cleanly.'
