param([string]$Exe='cache/phase7-audit/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-audit/churn',[ValidateRange(100,1000)][int]$Cycles=100)
$ErrorActionPreference='Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path -LiteralPath $Exe).Path
$root=[IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$config=Join-Path $root 'config.toml'
(Get-Content config/default.toml -Raw).Replace('confirm_close_busy = true','confirm_close_busy = false') | Set-Content $config
$script=Join-Path $root 'churn.script'
$layout=Join-Path $root 'layout.txt'
$steps=@('wait_ms 400')
for($i=0;$i -lt $Cycles;$i++){ $steps+=@('exec_action new_tab','wait_ms 30',"snapshot_layout $(Join-Path $root "opened-$i.txt")",'exec_action close_tab','wait_ms 30') }
$steps+=@("snapshot_layout $layout",'quit')
$steps|Set-Content $script
$line=(@('--test-hidden','--config',$config,'--profile','cmd','--test-script',$script) | ForEach-Object {'"'+$_+'"'}) -join ' '
$watch=[Diagnostics.Stopwatch]::StartNew()
$p=Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory (Split-Path $path) -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
try {
 if(-not $p.WaitForExit(60000)){throw 'Churn timeout'}
 if($p.ExitCode -ne 0){throw "Churn exit $($p.ExitCode)"}
 $text=Get-Content $layout -Raw
 if(-not $text.Contains('TABS=1') -or -not $text.Contains('SESSIONS=1')){throw 'Churn did not retain exactly the original session'}
 for($i=0;$i -lt $Cycles;$i++){ $opened=Get-Content (Join-Path $root "opened-$i.txt") -Raw;if(-not $opened.Contains('TABS=2 SESSIONS=2')){throw "Creation failed at cycle $i"} }
 $orphans=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)")
 if($orphans.Count){throw 'Churn child process remains'}
 [pscustomobject]@{Cycles=$Cycles;WallSeconds=$watch.Elapsed.TotalSeconds;Exit=$p.ExitCode;RemainingDirectChildren=$orphans.Count;BuildSha256=(Get-FileHash $path).Hash;Note='Lifecycle check, not independent timing trials or per-cycle handle/memory leak proof'}|ConvertTo-Json|Set-Content (Join-Path $root 'result.json')
 Write-Output "PHASE7_CHURN PASS cycles=$Cycles"
}finally{ $p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F | Out-Null};$p.Dispose() }

