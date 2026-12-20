param([string]$Exe='cache/phase7-memory/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-memory/silent-capture')
$ErrorActionPreference='Stop';Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path $Exe).Path;$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$bin=Join-Path $root 'bin';New-Item -ItemType Directory -Force $bin|Out-Null;Copy-Item $path (Join-Path $bin 'fano.exe');Copy-Item (Join-Path (Split-Path $path) 'ghostty-vt.dll') (Join-Path $bin 'ghostty-vt.dll');$path=Join-Path $bin 'fano.exe'
$config=Join-Path $root 'config.toml';(Get-Content config/default.toml -Raw).Replace('blink = true','blink = false')|Set-Content $config
$script=Join-Path $root 'silent.script';@('wait_ms 800','exec_action start_capture',"snapshot_resources $(Join-Path $root 'started.json')",'wait_ms 61000',"snapshot_resources $(Join-Path $root 'expired.json')",'exec_action discard_capture',"snapshot_resources $(Join-Path $root 'discarded.json')",'quit')|Set-Content $script
$line=(@('--test-hidden','--config',$config,'--profile','cmd','--shell-args','/d /q /k','--test-script',$script)|ForEach-Object{'"'+$_+'"'})-join ' '
$p=Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
try{
 if(-not $p.WaitForExit(60000)){if(-not $p.WaitForExit(12000)){throw 'Silent capture timeout'}}
 if($p.ExitCode -ne 0){throw "Silent capture exit $($p.ExitCode)"}
 $started=Get-Content (Join-Path $root 'started.json') -Raw|ConvertFrom-Json;$expired=Get-Content (Join-Path $root 'expired.json') -Raw|ConvertFrom-Json;$discarded=Get-Content (Join-Path $root 'discarded.json') -Raw|ConvertFrom-Json
 if($started.captures_recording -ne 1 -or $expired.captures_recording -ne 0 -or $discarded.capture_capacity_bytes -ne 0){throw 'Capture timer/discard mismatch'}
 [pscustomobject]@{Exit=0;Blink=$false;StartedRecording=$started.captures_recording;ExpiredRecording=$expired.captures_recording;DiscardedCapacityBytes=$discarded.capture_capacity_bytes;BuildSha256=(Get-FileHash $path).Hash}|ConvertTo-Json|Set-Content (Join-Path $root 'result.json')
 Write-Output 'PHASE7_SILENT_CAPTURE PASS'
}finally{$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}
