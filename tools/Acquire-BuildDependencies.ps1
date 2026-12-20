#Requires -Version 7.2
param([switch]$Download, [switch]$VerifyOnly)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $root
try {
    $pins = (Get-Content deps/dependencies.json -Raw | ConvertFrom-Json).dependencies
    foreach ($item in @(
        @{ Path=$pins.zig.exe_path; Script='experiments/A1/Acquire.ps1' },
        @{ Path=$pins.libghostty_vt.dll_path; Script='experiments/A0/Verify.ps1' }
    )) {
        if (-not (Test-Path -LiteralPath $item.Path)) {
            if (-not $Download -or $VerifyOnly) { throw "Missing $($item.Path); use -Download after reviewing prerequisites." }
            # Pinned historical helpers require modern .NET conversion APIs.
            & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $item.Script -Download
            if ($LASTEXITCODE -ne 0) { throw "Acquisition failed: $($item.Script)" }
        }
    }
    # Vendored parser files are supplied in source; retain existing hash policy.
    & ./deps/Acquire.ps1 -VerifyOnly
} finally { Pop-Location }
