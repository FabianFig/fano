param([string]$Exe='cache/phase7-memory/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-memory/lifecycle',[ValidateRange(100,1000)][int]$Cycles=100,[int]$Warmup=10)
$ErrorActionPreference='Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path -LiteralPath $Exe).Path
$root=[IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root|Out-Null
$benchBin=Join-Path $root 'bin';New-Item -ItemType Directory -Force $benchBin|Out-Null
Copy-Item $path (Join-Path $benchBin 'fano.exe');Copy-Item (Join-Path (Split-Path $path) 'ghostty-vt.dll') (Join-Path $benchBin 'ghostty-vt.dll');$path=Join-Path $benchBin 'fano.exe'
$config=Join-Path $root 'config.toml'
(Get-Content config/default.toml -Raw).Replace('confirm_close_busy = true','confirm_close_busy = false')|Set-Content $config
$script=Join-Path $root 'lifecycle.script'
$steps=@('wait_ms 1500',"snapshot_resources initial.json")
for($i=0;$i -lt ($Warmup+$Cycles);$i++){
 $steps+=@('exec_action new_tab','wait_ms 60',"snapshot_resources opened-$i.json",'exec_action close_tab','wait_ms 60',"snapshot_resources closed-$i.json")
}
$steps+=@('wait_ms 3000',"snapshot_resources recovered.json",'quit')
$steps|Set-Content $script
if((Get-Item $script).Length -gt 256*1024){throw "Fixture exceeds script admission limit"}
$argsLine=(@('--test-hidden','--config',$config,'--profile','cmd','--test-script',$script)|ForEach-Object{'"'+$_+'"'})-join ' '
$p=Start-Process -FilePath $path -ArgumentList $argsLine -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
$raw=[Collections.Generic.List[object]]::new();$watch=[Diagnostics.Stopwatch]::StartNew()
try{
 while(-not $p.HasExited){
  $p.Refresh()
  if($p.HasExited){break}
  $raw.Add([pscustomobject]@{ElapsedMs=$watch.Elapsed.TotalMilliseconds;PrivateBytes=$p.PrivateMemorySize64;WorkingSetBytes=$p.WorkingSet64;Handles=$p.HandleCount;Threads=$p.Threads.Count})
  if($watch.Elapsed.TotalSeconds -gt (($Cycles+$Warmup)*0.6+30)){throw 'Lifecycle timeout'}
  Start-Sleep -Milliseconds 100
 }
 if($p.ExitCode -ne 0){throw "Lifecycle exit $($p.ExitCode)"}
 $closed=@();$opened=@()
 for($i=0;$i -lt ($Warmup+$Cycles);$i++){
  $a=Get-Content (Join-Path $root "opened-$i.json") -Raw|ConvertFrom-Json
  $b=Get-Content (Join-Path $root "closed-$i.json") -Raw|ConvertFrom-Json
  if($a.sessions -ne 2 -or $b.sessions -ne 1){throw "Session creation/recovery mismatch $i"}
  if($i -ge $Warmup){$closed+=$b;$opened+=$a}
 }
 $recovered=Get-Content (Join-Path $root 'recovered.json') -Raw|ConvertFrom-Json
 $slopes=[ordered]@{}
 foreach($field in @('private_bytes_os','working_set_bytes_os','handles_os','known_session_application_bytes')){
  $mean=($closed|Measure-Object -Property $field -Average).Average
  $xbar=($closed.Count-1)/2.0;$num=0.0;$den=0.0
  for($i=0;$i -lt $closed.Count;$i++){$x=$i-$xbar;$num+=$x*($closed[$i].$field-$mean);$den+=$x*$x}
  $slopes[$field]=[pscustomobject]@{PerCycle=$num/$den;First=$closed[0].$field;Last=$closed[-1].$field;Min=($closed.$field|Measure-Object -Minimum).Minimum;Max=($closed.$field|Measure-Object -Maximum).Maximum;After3SecondRecovery=$recovered.$field}
 }
 $children=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)")
 if($children.Count){throw 'Child process remains'}
 [pscustomobject]@{Cycles=$Cycles;Warmup=$Warmup;BuildSha256=(Get-FileHash $path).Hash;Seconds=$watch.Elapsed.TotalSeconds;Samples=$raw.Count;ClosedSessionSlopes=$slopes;ObservedThreads=($raw.Threads|Measure-Object -Minimum -Maximum);RemainingDirectChildren=$children.Count;Notes='One run; OLS slope after warmup, no invented leak threshold; app accounting is a lower bound and excludes engine/allocator/driver'}|ConvertTo-Json -Depth 6|Set-Content (Join-Path $root 'summary.json')
 Write-Output "PHASE7_LIFECYCLE PASS measured=$Cycles warmup=$Warmup"
}finally{
 $raw|Export-Csv (Join-Path $root 'samples.csv')
 $p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()
}

