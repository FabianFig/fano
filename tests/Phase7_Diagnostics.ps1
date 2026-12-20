param(
    [string]$Exe = 'cache/phase7-dev/ordinary/Debug/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-dev/hidden-diagnostics'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repo
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$script = Join-Path $root 'diagnostics.script'
$protocol = Join-Path $root 'protocol.txt'
$metrics = Join-Path $root 'metrics.txt'
$palette = Join-Path $root 'palette.txt'
$filtered = Join-Path $root 'filtered.txt'
$closed = Join-Path $root 'closed.txt'
@"
wait_ms 500
send_hotkey 55 7
wait_ms 150
snapshot_modal $protocol
modal_close
exec_action toggle_metrics
wait_ms 150
snapshot_modal $metrics
modal_close
send_hotkey 46 7
wait_ms 150
snapshot_modal $palette
type_ui protocol
wait_ms 150
snapshot_modal $filtered
modal_close
exec_action start_capture
type echo PHASE7_CAPTURE_OK
enter
wait_text_strict PHASE7_CAPTURE_OK 5000
exec_action stop_capture
exec_action discard_capture
snapshot_modal $closed
quit
"@ | Set-Content -LiteralPath $script -Encoding UTF8
$arguments = @('--test-hidden','--no-config','--profile','cmd','--test-script',$script)
$line = ($arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
$process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt') -RedirectStandardOutput (Join-Path $root 'stdout.txt')
if (-not $process.WaitForExit(25000)) {
    & taskkill.exe /PID $process.Id /T /F | Out-Null
    throw 'Phase 7 diagnostic fixture timed out.'
}
if ($process.ExitCode -ne 0) { throw "Phase 7 diagnostic fixture exited $($process.ExitCode)" }
$p = Get-Content -LiteralPath $protocol -Raw
$m = Get-Content -LiteralPath $metrics -Raw
$a = Get-Content -LiteralPath $palette -Raw
$f = Get-Content -LiteralPath $filtered -Raw
$c = Get-Content -LiteralPath $closed -Raw
if (-not $p.Contains('KIND=protocol_inspector') -or -not $m.Contains('KIND=metrics_inspector') -or
    -not $a.Contains('KIND=action_palette') -or -not $f.Contains('KIND=action_palette') -or
    -not $f.Contains('toggle_inspector') -or -not $c.Contains('OPEN=false')) {
    throw 'Phase 7 modal snapshots did not match the expected interaction.'
}
Write-Output 'PHASE7_DIAGNOSTICS_HIDDEN PASS'
