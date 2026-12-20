param(
    [ValidateRange(3, 100)][int]$Trials = 10,
    [string]$Baseline = 'cache/phase5-baseline-build/build/release-fast/bin/fano.exe',
    [string]$Production = 'build/release-fast/bin/fano.exe',
    [string]$Candidate = 'build/candidate/release-fast/bin/fano-gfx.exe',
    [string]$OutDir = 'cache/phase5-bench'
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$root = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$fixture = Join-Path $root 'text.cmd'
$script = Join-Path $root 'text.script'
$on = Join-Path $root 'enabled.toml'
$off = Join-Path $root 'default.toml'
@'
@echo off
for /L %%i in (1,1,3000) do echo P5_ROW_%%i abcdefghijklmnopqrstuvwxyz0123456789
echo P5_BENCH_DONE
'@ | Set-Content -LiteralPath $fixture -Encoding ASCII
@('wait_text_strict P5_BENCH_DONE 12000','wait_ms 250','quit') | Set-Content -LiteralPath $script -Encoding ASCII
@('[graphics]','enabled = true') | Set-Content -LiteralPath $on -Encoding ASCII
'# Built-in defaults' | Set-Content -LiteralPath $off -Encoding ASCII

function Format-WinArgs([string[]]$ArgsList) {
    ($ArgsList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ }
    }) -join ' '
}

$cases = @(
    @{ Name='phase4b'; Path=(Resolve-Path -LiteralPath $Baseline).Path; Config=$off },
    @{ Name='production'; Path=(Resolve-Path -LiteralPath $Production).Path; Config=$off },
    @{ Name='candidate_disabled'; Path=(Resolve-Path -LiteralPath $Candidate).Path; Config=$off },
    @{ Name='candidate_unused'; Path=(Resolve-Path -LiteralPath $Candidate).Path; Config=$on }
)
$rows = foreach ($trial in 0..$Trials) {
    for ($i = 0; $i -lt $cases.Length; $i++) {
        $case = $cases[($i + $trial) % $cases.Length]
        $diag = Join-Path $root "$($case.Name)-$trial.json"
        if (Test-Path -LiteralPath $diag) { Clear-Content -LiteralPath $diag }
        $child = '/d /q /k call "{0}"' -f $fixture
        $argsLine = Format-WinArgs @('--config', $case.Config, '--conpty', 'inbox', '--profile', 'cmd',
            '--shell-args', $child, '--test-script', $script, '--diag-out', $diag, '--opaque-fallback',
            '--width', '800', '--height', '660')
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $process = Start-Process -FilePath $case.Path -WorkingDirectory (Split-Path $case.Path) -ArgumentList $argsLine -PassThru
        $null = $process.Handle
        try {
            if (-not $process.WaitForExit(16000)) { throw "$($case.Name) $trial timed out" }
            if ($process.ExitCode -ne 0) { throw "$($case.Name) $trial exit=$($process.ExitCode)" }
        } finally {
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
        }
        $d = Get-Content -LiteralPath $diag -Raw | ConvertFrom-Json
        if ($d.frames_presented -lt 1 -or $d.pty_out_bytes -lt 100000) { throw "Incomplete benchmark output" }
        if ($trial -gt 0) {
            [pscustomobject]@{
                case=$case.Name; trial=$trial; first_frame_us=$d.first_frame_from_entry_us
                wall_ms=[Math]::Round($watch.Elapsed.TotalMilliseconds, 2); out_bytes=$d.pty_out_bytes
                private_bytes=$d.private_bytes; working_set_bytes=$d.working_set_bytes
                handles=$d.handle_count; frames=$d.frames_presented
                cpu_peak_graphics=$d.graphics.process_cpu_peak; gpu_peak_graphics=$d.graphics.process_gpu_peak
            }
        }
    }
}
$rows | Export-Csv -LiteralPath (Join-Path $root 'text.csv') -NoTypeInformation
function Quantile([double[]]$Values, [double]$P) {
    $ordered = @($Values | Sort-Object)
    $ordered[[Math]::Max(0, [Math]::Ceiling($P * $ordered.Count) - 1)]
}
$summary = foreach ($case in $cases) {
    $measurements = @($rows | Where-Object case -eq $case.Name)
    [pscustomobject]@{
        case=$case.Name; sha256=(Get-FileHash -LiteralPath $case.Path -Algorithm SHA256).Hash
        trials=$measurements.Count
        p50_first_frame_us=(Quantile $measurements.first_frame_us 0.5)
        p95_first_frame_us=(Quantile $measurements.first_frame_us 0.95)
        p50_private_mib=[Math]::Round((Quantile $measurements.private_bytes 0.5) / 1MB, 2)
        p50_working_set_mib=[Math]::Round((Quantile $measurements.working_set_bytes 0.5) / 1MB, 2)
        p50_handles=(Quantile $measurements.handles 0.5)
        min_out_bytes=(Quantile $measurements.out_bytes 0)
        max_out_bytes=(Quantile $measurements.out_bytes 1)
    }
}
$summary | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'summary.json') -Encoding UTF8
$summary | Format-Table -AutoSize
