param(
    [string]$Exe = 'cache/phase7-audit/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-audit/idle',
    [ValidateRange(60,3600)][int]$Seconds = 600,
    [ValidateSet(1,2,4,8,16)][int]$Sessions = 1
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$script = Join-Path $root 'idle.script'
$steps = @('wait_ms 2000')
for ($i=1; $i -lt $Sessions; $i++) { $steps += @('exec_action new_tab','wait_ms 250') }
$accounting = Join-Path $root 'accounting.txt'
$steps += @("wait_ms $((($Seconds+15)*1000))",'exec_action toggle_metrics',"snapshot_modal $accounting",'modal_close','quit')
$steps | Set-Content -LiteralPath $script -Encoding UTF8
$diag = Join-Path $root 'diag.json'
$arguments = @('--test-hidden','--no-config','--profile','cmd','--shell-args','/d /q /k','--test-script',$script,'--diag-out',$diag)
$line = ($arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
$meta = [ordered]@{ Schema=1; BuildSha256=(Get-FileHash $exePath).Hash; Seconds=$Seconds; Sessions=$Sessions; SampleIntervalSeconds=1; Observation='disabled'; View='hidden'; Endpoint='GetProcess: Fano process only'; CpuUnits='process CPU seconds, not machine normalized'; MemoryUnits='bytes'; Excludes='child processes, GPU residency, display latency'; LogicalProcessors=[Environment]::ProcessorCount; OS=[Environment]::OSVersion.VersionString; BackgroundLoad='Uncontrolled owner workstation; other work may be active' }
$meta | ConvertTo-Json | Set-Content (Join-Path $root 'parameters.json')
$process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
$samples = [Collections.Generic.List[object]]::new()
try {
    Start-Sleep -Seconds (3 + [Math]::Ceiling($Sessions*0.25))
    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($i=0; $i -le $Seconds; $i++) {
        $p = Get-Process -Id $process.Id -ErrorAction Stop
        $samples.Add([pscustomobject]@{ Index=$i; ElapsedSeconds=$timer.Elapsed.TotalSeconds; CpuSeconds=$p.TotalProcessorTime.TotalSeconds; PrivateBytes=$p.PrivateMemorySize64; WorkingSetBytes=$p.WorkingSet64; Handles=$p.HandleCount; Threads=$p.Threads.Count })
        if ($i -lt $Seconds) { Start-Sleep -Seconds 1 }
    }
    $samples | Export-Csv (Join-Path $root 'samples.csv')
    if (-not $process.WaitForExit(30000)) { throw 'Idle fixture failed to finish' }
    if ($process.ExitCode -ne 0) { throw "Idle fixture exit $($process.ExitCode)" }
    $accountingText = Get-Content -LiteralPath $accounting -Raw
    if (-not $accountingText.Contains("sessions $Sessions;")) { throw 'Session count mismatch' }
    $summary = foreach ($window in @(60,$Seconds) | Select-Object -Unique) {
        $slice = @($samples | Where-Object { $_.Index -le $window })
        $sorted = @($slice.PrivateBytes | Sort-Object)
        $cpu = $slice[-1].CpuSeconds - $slice[0].CpuSeconds
        $elapsed = $slice[-1].ElapsedSeconds - $slice[0].ElapsedSeconds
        [pscustomobject]@{ RequestedSeconds=$window; ActualSeconds=$elapsed; Samples=$slice.Count; CpuSeconds=$cpu; CpuMachinePercent=100*$cpu/$elapsed/[Environment]::ProcessorCount; PrivateMedianBytes=$sorted[[int][Math]::Floor(($sorted.Count-1)/2)]; PrivateP95Bytes=$sorted[[Math]::Ceiling($sorted.Count*0.95)-1]; PrivateP99Bytes=$sorted[[Math]::Ceiling($sorted.Count*0.99)-1]; PrivateMaxBytes=$sorted[-1]; Note='Memory sample quantiles within one run; not independent trial quantiles' }
    }
    $summary | ConvertTo-Json | Set-Content (Join-Path $root 'summary.json')
    Write-Output "PHASE7_IDLE PASS seconds=$Seconds sessions=$Sessions samples=$($samples.Count)"
} finally {
    $samples | Export-Csv (Join-Path $root 'samples.csv')
    $process.Refresh()
    if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
    $process.Dispose()
}



