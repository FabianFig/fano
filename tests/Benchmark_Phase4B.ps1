param(
    [string]$Exe = 'build/release-fast/bin/fano.exe',
    [string]$OutDir = 'cache/phase4b-bench'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repoRoot

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
New-Item -ItemType Directory -Force $OutDir | Out-Null
$outRoot = (Resolve-Path $OutDir).Path

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_.Replace('"', '\"')) + '"' }
        elseif ($_ -eq '') { '""' }
        else { $_ }
    }) -join ' '
}

function Stop-ProcessTree([int]$RootPid) {
    try { & taskkill.exe /PID $RootPid /T /F 2>$null | Out-Null } catch {}
    try { Stop-Process -Id $RootPid -Force -ErrorAction SilentlyContinue } catch {}
}

$cfgPath = Join-Path $outRoot 'bench_cfg.toml'
[IO.File]::WriteAllText($cfgPath, @"
default_profile = "cmd"
[terminal]
scrollback_lines = 10000
[window]
backdrop = "acrylic"
background_opacity = 0.78
[search]
case_sensitive = false
regex = false
wrap = true
scope = "pane"
"@, [Text.Encoding]::ASCII)

# 1. Passive profile & WSL discovery overhead timing (--list-profiles)
$swList = [Diagnostics.Stopwatch]::StartNew()
$listOut = & $exePath --config $cfgPath --list-profiles 2>&1 | Out-String
$swList.Stop()
$catalogMs = [Math]::Round($swList.Elapsed.TotalMilliseconds, 2)
$diagUs = 0.0
if ($listOut -match 'Discovered Catalog \([^,]+,\s*wsl_distros=(\d+),\s*([0-9.]+)us\)') {
    $diagUs = [double]$Matches[2]
}

# 2. Large-scrollback search benchmark (~5000 lines generated cleanly in cmd session + literal CI, literal CS, regex search timings)
$scriptPath = Join-Path $outRoot 'search_bench_script.txt'
$diagPath = Join-Path $outRoot 'search_bench_diag.json'
$snapCi = Join-Path $outRoot 'b_ci.txt'
$snapCs = Join-Path $outRoot 'b_cs.txt'
$snapRx = Join-Path $outRoot 'b_rx.txt'
Remove-Item $diagPath,$snapCi,$snapCs,$snapRx -Force -ErrorAction SilentlyContinue

[IO.File]::WriteAllText($scriptPath, @"
wait_text_strict > 5000
type for /L %i in (1,1,3500) do @echo BENCH_ROW_%i_Alpha_Item
enter
wait_text_strict BENCH_ROW_3500_Alpha_Item 20000
wait_ms 100
search_open
type __NO_KEY__
search_clear
search_type Alpha_Item
wait_ms 150
snapshot_search $snapCi
exec_action toggle_search_case
wait_ms 150
snapshot_search $snapCs
search_clear
exec_action toggle_search_regex
search_type ^BENCH_ROW_[0-9]{3,4}_Alpha_Item$
wait_ms 200
snapshot_search $snapRx
quit
"@, [Text.Encoding]::ASCII)

# Run script using measured stopwatch per phase via dedicated micro-runs for clean isolated CPU timings
$benchRuns = @{}
foreach ($mode in @('literal_ci', 'literal_cs', 'regex')) {
    $modeScript = Join-Path $outRoot "bench_${mode}.txt"
    $modeSnap = Join-Path $outRoot "bench_${mode}_snap.txt"
    $modeDiag = Join-Path $outRoot "bench_${mode}_diag.json"
    Remove-Item $modeSnap,$modeDiag -Force -ErrorAction SilentlyContinue

    $toggleCmd = switch ($mode) {
        'literal_ci' { '' }
        'literal_cs' { "exec_action toggle_search_case`r`n" }
        'regex' { "exec_action toggle_search_regex`r`n" }
    }
    $needle = if ($mode -eq 'regex') { 'BENCH_ROW_[0-9]{3,4}_Alpha_Item' } else { 'Alpha_Item' }

    [IO.File]::WriteAllText($modeScript, @"
wait_text_strict > 5000
type for /L %i in (1,1,3000) do @echo BENCH_ROW_%i_Alpha_Item
enter
wait_text_strict BENCH_ROW_3000_Alpha_Item 20000
search_open
${toggleCmd}search_type ${needle}
wait_ms 50
snapshot_search $modeSnap
quit
"@, [Text.Encoding]::ASCII)

    $args = Format-WinArgs @('--config', $cfgPath, '--diag-out', $modeDiag, '--test-script', $modeScript, '--stay-open')
    $p = Start-Process -FilePath $exePath -WorkingDirectory $binDir -ArgumentList $args -PassThru
    if (-not $p.WaitForExit(35000)) {
        Stop-ProcessTree $p.Id
        throw "Benchmark run $mode timed out"
    }
    if ($p.ExitCode -ne 0) { throw "Benchmark run $mode failed with exit=$($p.ExitCode)" }
    $benchRuns[$mode] = @{
        diag = (Get-Content $modeDiag -Raw | ConvertFrom-Json)
        snap = (Get-Content $modeSnap -Raw)
    }
}

function Get-Percentile([double[]]$Arr, [double]$Pct) {
    if (-not $Arr -or $Arr.Count -eq 0) { return 0.0 }
    $sorted = @($Arr | Sort-Object)
    $idx = [Math]::Min($sorted.Count - 1, [Math]::Max(0, [int][Math]::Floor(($sorted.Count - 1) * $Pct)))
    return [Math]::Round($sorted[$idx], 2)
}

$summary = [PSCustomObject]@{
    timestamp = (Get-Date).ToString('o')
    executable = $exePath
    passive_discovery_wall_ms = $catalogMs
    passive_discovery_in_proc_us = $diagUs
    scrollback_3000_lines = [PSCustomObject]@{
        literal_ci_snap = $benchRuns['literal_ci'].snap.Trim()
        literal_ci_prep_p95_us = Get-Percentile @($benchRuns['literal_ci'].diag.frame_samples | ForEach-Object { [double]$_.prep_us }) 0.95
        literal_ci_present_p95_us = Get-Percentile @($benchRuns['literal_ci'].diag.frame_samples | ForEach-Object { [double]$_.present_us }) 0.95
        literal_ci_priv_mib = [Math]::Round($benchRuns['literal_ci'].diag.private_bytes / 1MB, 2)
        literal_ci_ws_mib = [Math]::Round($benchRuns['literal_ci'].diag.working_set_bytes / 1MB, 2)
        literal_cs_snap = $benchRuns['literal_cs'].snap.Trim()
        literal_cs_prep_p95_us = Get-Percentile @($benchRuns['literal_cs'].diag.frame_samples | ForEach-Object { [double]$_.prep_us }) 0.95
        literal_cs_present_p95_us = Get-Percentile @($benchRuns['literal_cs'].diag.frame_samples | ForEach-Object { [double]$_.present_us }) 0.95
        regex_snap = $benchRuns['regex'].snap.Trim()
        regex_prep_p95_us = Get-Percentile @($benchRuns['regex'].diag.frame_samples | ForEach-Object { [double]$_.prep_us }) 0.95
        regex_present_p95_us = Get-Percentile @($benchRuns['regex'].diag.frame_samples | ForEach-Object { [double]$_.present_us }) 0.95
    }
}

$outJson = Join-Path $outRoot 'phase4b_bench.json'
[IO.File]::WriteAllText($outJson, ($summary | ConvertTo-Json -Depth 5), [Text.Encoding]::ASCII)
Write-Host "Phase 4B benchmarks written -> $outJson"
Get-Content $outJson
