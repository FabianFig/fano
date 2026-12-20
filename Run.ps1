param(
    [ValidateSet('ReleaseFast', 'ReleaseSafe', 'Debug')]
    [string]$Build = 'ReleaseFast',
    [string]$Profile = '',
    [string]$Backdrop = '',
    [string]$ConPty = '',
    [string[]]$ExtraArgs = @()
)

$ErrorActionPreference = 'Stop'
$subDir = switch ($Build) {
    'ReleaseFast' { 'release-fast' }
    'ReleaseSafe' { 'release-safe' }
    'Debug' { 'debug' }
}

$exe = Join-Path $PSScriptRoot "build/$subDir/bin/fano.exe"
if (!(Test-Path $exe)) {
    throw "Executable not found: $exe. Run .\Build.ps1 -Optimize $Build first."
}

$launchArgs = @()
if ($Profile) { $launchArgs += @('--profile', $Profile) }
if ($Backdrop) { $launchArgs += @('--backdrop', $Backdrop) }
if ($ConPty) { $launchArgs += @('--conpty', $ConPty) }
if ($ExtraArgs.Count -gt 0) { $launchArgs += $ExtraArgs }

& $exe @launchArgs
