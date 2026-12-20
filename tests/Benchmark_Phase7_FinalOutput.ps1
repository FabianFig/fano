param([string]$Exe='cache/phase7-final/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-final/output',[int]$Trials=10,[int[]]$SizesMiB=@(1,10,100))
$ErrorActionPreference='Stop';Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path $Exe).Path;$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$bin=Join-Path $root 'bin';New-Item -ItemType Directory -Force $bin|Out-Null;Copy-Item $path (Join-Path $bin 'fano.exe');Copy-Item (Join-Path (Split-Path $path) 'ghostty-vt.dll') (Join-Path $bin 'ghostty-vt.dll');$path=Join-Path $bin 'fano.exe'
$probe=(Resolve-Path cache/phase7-final/output-probe.exe).Path
$results=@()
function Args-Line([string[]]$a){($a|ForEach-Object{'"'+$_+'"'})-join ' '}
foreach($size in $SizesMiB){for($trial=0;$trial -lt $Trials;$trial++){for($slot=0;$slot -lt 3;$slot++){
 $mode=@('disabled','collecting','overlay')[($trial+$slot)%3];$bytes=[long]$size*1MB;$stem="$size-$mode-$trial"
 $script=Join-Path $root "$stem.script";$diag=Join-Path $root "$stem.diag.json";$resource=Join-Path $root "$stem.resources.json";$snapshot=Join-Path $root "$stem.txt"
 $steps=@('wait_ms 300');if($mode -eq 'collecting'){$steps+='collect_protocol on'}elseif($mode -eq 'overlay'){$steps+='exec_action toggle_inspector'}
 $steps+=@('type g',"wait_text_strict P7_DONE_$bytes 60000","snapshot_resources $resource","snapshot $snapshot",'quit');$steps|Set-Content $script
 $line=Args-Line @('--test-hidden','--no-config','--profile','cmd','--shell',$probe,'--shell-args',"--flood $bytes",'--test-script',$script,'--diag-out',$diag)
 $watch=[Diagnostics.Stopwatch]::StartNew();$p=Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory $bin -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root "$stem.stderr")
 try{if(-not $p.WaitForExit(60000)){if(-not $p.WaitForExit(15000)){throw "$stem timeout"}};if($p.ExitCode -ne 0){throw "$stem exit $($p.ExitCode)"}}finally{$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}
 $watch.Stop();$d=Get-Content $diag -Raw|ConvertFrom-Json;$r=Get-Content $resource -Raw|ConvertFrom-Json;$text=Get-Content $snapshot -Raw
 if($d.pty_out_bytes -lt $bytes -or -not $text.Contains("P7_DONE_$bytes")){throw "$stem output size/final-state mismatch: received $($d.pty_out_bytes)"}
 if($mode -ne 'disabled' -and ($r.inspector_count -ne 1 -or $r.inspector_retained_events -eq 0)){throw "$stem observation missing"}
 $match=[regex]::Match($text,'P7_SOURCE_QPC (\d+) (\d+)');if(-not $match.Success){throw "$stem source timing missing"}
 $seconds=([long]$match.Groups[2].Value-[long]$match.Groups[1].Value)/[double][Diagnostics.Stopwatch]::Frequency
 $results+=[pscustomobject]@{SizeMiB=$size;Mode=$mode;Trial=$trial;SourceWriteSeconds=$seconds;LaunchToExitMs=$watch.Elapsed.TotalMilliseconds;PtyReceivedBytes=$d.pty_out_bytes;SourcePayloadBytes=$bytes;PrivateBytes=$d.private_bytes;WorkingSetBytes=$d.working_set_bytes;Frames=$d.frames_presented;FanoSha256=(Get-FileHash $path).Hash;ProbeSha256=(Get-FileHash $probe).Hash;Endpoint='source first-to-last WriteFile; launch-to-exit separately includes fixed 300ms gate and startup; final marker and minimum received bytes verified, ConPTY transforms are not byte identity'}
 $results|ConvertTo-Json -Depth 4|Set-Content (Join-Path $root 'results.json')
 Write-Output "$stem PASS source_s=$([Math]::Round($seconds,4)) received=$($d.pty_out_bytes)"
}}}
