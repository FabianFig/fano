param(
    [string]$Exe = 'cache/phase7-final/ordinary/ReleaseFast/bin/fano.exe',
    [string]$Recording = 'cache/phase7-final/qualified-viewer-ordinary/maximum.fanocap',
    [string]$OutDir = 'cache/phase7-final/qualified-viewer-timing',
    [int]$Trials = 30
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
if ($Trials -lt 1 -or $Trials -gt 100) { throw 'Trials must be 1..100' }
$path = (Resolve-Path -LiteralPath $Exe).Path
$file = (Resolve-Path -LiteralPath $Recording).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force -Path $root | Out-Null
$buildHash = (Get-FileHash -LiteralPath $path).Hash
$recordingHash = (Get-FileHash -LiteralPath $file).Hash
$results = @()
for ($trial = 0; $trial -lt $Trials; $trial++) {
    $stdout = Join-Path $root "$trial.stdout"
    $stderr = Join-Path $root "$trial.stderr"
    $line = (@('--view-capture', $file, '--test-hidden', '--replay-view-test') | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory (Split-Path $path) -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    try {
        if (-not $process.WaitForExit(25000)) { throw "Trial $trial timeout" }
        $watch.Stop()
        if ($process.ExitCode -ne 0 -or -not (Get-Content -LiteralPath $stdout -Raw).Contains('REPLAY_VIEW_TEST PASS')) { throw "Trial $trial failed" }
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)")
        if ($children.Count) { throw 'Replay child process observed' }
        $results += [pscustomobject]@{
            Trial = $trial
            WallMs = $watch.Elapsed.TotalMilliseconds
            BuildSha256 = $buildHash
            RecordingSha256 = $recordingHash
            FileBytes = (Get-Item -LiteralPath $file).Length
            Exit = $process.ExitCode
            Children = $children.Count
            Endpoint = 'Parent launch through exit: maximum-file viewer draw/step/reconstruct/restart/cancel/resize/recovery/timer selftest; includes startup/render, excludes CIM check; not isolated seek or display latency'
        }
        $results | ConvertTo-Json | Set-Content (Join-Path $root 'samples.json')
    } finally {
        $process.Refresh()
        if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
        $process.Dispose()
    }
}
Write-Output "PHASE7_REPLAY_TIMING PASS trials=$Trials"
