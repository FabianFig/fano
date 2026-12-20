param(
    [string]$Exe = 'cache/phase7-dev/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-dev/benchmark-app',
    [ValidateRange(3,20)][int]$Trials = 5
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repo
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$fixture = Join-Path $root 'output.cmd'
@'
@echo off
for /L %%i in (1,1,10000) do echo P7_ROW_%%i abcdefghijklmnopqrstuvwxyz0123456789
echo P7_BENCH_DONE
'@ | Set-Content -LiteralPath $fixture -Encoding ASCII

function Format-WinArgs([string[]]$Arguments) {
    return ($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
}

$results = @()
for ($trial = 0; $trial -lt $Trials; $trial++) {
    $order = if ($trial % 2 -eq 0) { @($false,$true) } else { @($true,$false) }
    foreach ($enabled in $order) {
        $name = if ($enabled) { 'inspector' } else { 'disabled' }
        $stem = "$name-$trial"
        $script = Join-Path $root "$stem.script"
        $diag = Join-Path $root "$stem.json"
        $steps = @('wait_ms 400')
        if ($enabled) { $steps += 'exec_action toggle_inspector' }
        $steps += @("type call `"$fixture`"", 'enter', 'wait_text_strict P7_BENCH_DONE 12000', 'wait_ms 200', 'quit')
        $steps | Set-Content -LiteralPath $script -Encoding UTF8
        $argsLine = Format-WinArgs @('--test-hidden','--no-config','--profile','cmd','--shell-args','/d /q /k','--test-script',$script,'--diag-out',$diag)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $process = Start-Process -FilePath $exePath -ArgumentList $argsLine -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root "$stem.stderr")
        if (-not $process.WaitForExit(20000)) {
            & taskkill.exe /PID $process.Id /T /F | Out-Null
            throw "$stem timed out"
        }
        $watch.Stop()
        if ($process.ExitCode -ne 0) { throw "$stem exited $($process.ExitCode)" }
        $d = Get-Content -LiteralPath $diag -Raw | ConvertFrom-Json
        if ($d.pty_out_bytes -lt 400000) { throw "$stem emitted only $($d.pty_out_bytes) PTY bytes" }
        $prep = @($d.frame_samples | ForEach-Object { $_.prep_us } | Sort-Object)
        $results += [pscustomobject]@{
            Trial=$trial; Inspector=$enabled; WallMs=$watch.Elapsed.TotalMilliseconds;
            PtyOutBytes=$d.pty_out_bytes; ProcessUserUs=$d.process_user_us;
            FrameCount=$d.frames_presented; FramePrepMedianUs=if($prep.Count){$prep[[int][Math]::Floor(($prep.Count-1)/2)]}else{0};
            PrivateBytes=$d.private_bytes; WorkingSetBytes=$d.working_set_bytes;
            Diag=$diag
        }
        Write-Output "$stem PASS bytes=$($d.pty_out_bytes) frames=$($d.frames_presented) wall_ms=$([Math]::Round($watch.Elapsed.TotalMilliseconds,1))"
    }
}
$results | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $root 'results.json')
