param(
    [string]$Exe = 'cache/phase7-dev/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-dev/multisession'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repo
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$script = Join-Path $root 'multisession.script'
$metrics = Join-Path $root 'metrics.txt'
@"
wait_ms 400
exec_action new_tab
wait_ms 250
exec_action split_vertical
wait_ms 250
exec_action toggle_metrics
wait_ms 180
snapshot_modal $metrics
modal_close
quit
"@ | Set-Content -LiteralPath $script -Encoding UTF8
$arguments = @('--test-hidden','--no-config','--profile','cmd','--test-script',$script)
$line = ($arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
$process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
if (-not $process.WaitForExit(25000)) {
    & taskkill.exe /PID $process.Id /T /F | Out-Null
    throw 'Phase 7 multi-session fixture timed out.'
}
if ($process.ExitCode -ne 0) { throw "Phase 7 multi-session fixture exited $($process.ExitCode)" }
$text = Get-Content -LiteralPath $metrics -Raw
if (-not $text.Contains('KIND=metrics_inspector') -or -not $text.Contains('Tabs 2; sessions 3; active panes 2')) {
    throw 'Phase 7 multi-session accounting mismatch.'
}
Write-Output 'PHASE7_MULTISESSION_HIDDEN PASS'
