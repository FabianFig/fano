param(
 [string]$OutDir='cache/phase7-final/coexistence',
 [string]$Candidate='cache/phase7-final/graphics/ReleaseFast/bin/fano-gfx.exe',
 [string]$Ordinary='cache/phase7-final/ordinary/ReleaseFast/bin/fano.exe',
 [string]$Recording='cache/phase7-final/qualified-viewer-ordinary/maximum.fanocap'
)
$ErrorActionPreference='Stop';Set-Location (Join-Path $PSScriptRoot '..')
$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$candidate=(Resolve-Path $Candidate).Path
$ordinary=(Resolve-Path $Ordinary).Path
$recording=(Resolve-Path $Recording).Path
$backend=Join-Path (Split-Path $candidate) 'backend/1.26.261109003-preview';New-Item -ItemType Directory -Force $backend|Out-Null
Copy-Item -LiteralPath 'experiments/B1/backend/1.26.261109003-preview/conpty.dll','experiments/B1/backend/1.26.261109003-preview/OpenConsole.exe' -Destination $backend
$runner=Get-Content tests/Phase5_Graphics.ps1 -Raw
$runner=$runner.Replace("Set-Location (Join-Path `$PSScriptRoot '..')","Set-Location '$((Get-Location).Path.Replace("'","''"))'").Replace("Format-WinArgs @('--config'","Format-WinArgs @('--test-hidden', '--config'").Replace('        PassThru = $true','        PassThru = $true'+"`n"+'        WindowStyle = ''Hidden''')
$runner=$runner.Replace('    $steps += ''quit''','    $steps = @(''collect_protocol on'') + $steps + @("snapshot_resources $(Join-Path $root ''resources.json'')")'+"`n"+'    $steps += ''quit''')
$runnerPath=Join-Path $root 'recovery-hidden.ps1';$runner|Set-Content $runnerPath
$pwsh=(Get-Command pwsh).Source;$line=(@('-NoProfile','-File',$runnerPath,'-Exe',$candidate,'-OutDir',$root,'-Recovery','-Scenario','recovery_stage_3')|ForEach-Object{'"'+$_+'"'})-join ' '
$watch=[Diagnostics.Stopwatch]::StartNew();$p=Start-Process -FilePath $pwsh -ArgumentList $line -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $root 'graphics.stdout') -RedirectStandardError (Join-Path $root 'graphics.stderr')
try{
 $deadline=[DateTime]::UtcNow.AddSeconds(10);$app=$null
 while(-not $app -and [DateTime]::UtcNow -lt $deadline){$app=Get-CimInstance Win32_Process -Filter "Name='fano-gfx.exe'"|Where-Object{$_.ExecutablePath -eq $candidate}|Select-Object -First 1;if(-not $app){Start-Sleep -Milliseconds 30}}
 if(-not $app){throw 'Graphics process did not start'}
 $replayLine=(@('--view-capture',$recording,'--test-hidden','--replay-view-test')|ForEach-Object{'"'+$_+'"'})-join ' '
 $rp=Start-Process -FilePath $ordinary -ArgumentList $replayLine -WorkingDirectory (Split-Path $ordinary) -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $root 'replay.stdout') -RedirectStandardError (Join-Path $root 'replay.stderr')
 try{if(-not $rp.WaitForExit(15000) -or $rp.ExitCode -ne 0){throw 'Coexisting replay failed'}}finally{$rp.Refresh();if(-not $rp.HasExited){& taskkill.exe /PID $rp.Id /T /F|Out-Null};$rp.Dispose()}
 $overlapped=[bool](Get-CimInstance Win32_Process -Filter "ProcessId=$($app.ProcessId)")
 if(-not $p.WaitForExit(20000) -or $p.ExitCode -ne 0){throw "Graphics coexistence failed: $(Get-Content (Join-Path $root 'graphics.stderr') -Raw)"}
 $r=Get-Content (Join-Path $root 'resources.json') -Raw|ConvertFrom-Json
 if(-not $overlapped -or $r.inspector_count -ne 1 -or $r.inspector_retained_events -eq 0){throw 'No verified graphics/replay/observation overlap'}
 [pscustomobject]@{Overlap=$overlapped;ElapsedMs=$watch.Elapsed.TotalMilliseconds;InspectorCount=$r.inspector_count;Events=$r.inspector_retained_events;GraphicsSha256=(Get-FileHash $candidate).Hash;ReplaySha256=(Get-FileHash $ordinary).Hash;SeparateProcesses=$true;Endpoint='hidden device-loss/image restoration plus collecting observer while isolated replay creates/draws/seeks/restarts/recreates renderer'}|ConvertTo-Json|Set-Content (Join-Path $root 'result.json')
 Write-Output 'PHASE7_GRAPHICS_REPLAY_COEXISTENCE PASS'
}finally{$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}
