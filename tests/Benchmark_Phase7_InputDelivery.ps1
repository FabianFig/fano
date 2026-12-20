param([string]$Exe='cache/phase7-final/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-final/input-delivery',[int]$Trials=5,[int]$Samples=128,[int]$IntervalMs=10)
$ErrorActionPreference='Stop';Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path $Exe).Path;$probe=(Resolve-Path cache/phase7-final/output-probe.exe).Path;$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$bin=Join-Path $root 'bin';New-Item -ItemType Directory -Force $bin|Out-Null;Copy-Item $path (Join-Path $bin 'fano.exe');Copy-Item (Join-Path (Split-Path $path) 'ghostty-vt.dll') (Join-Path $bin 'ghostty-vt.dll');$path=Join-Path $bin 'fano.exe'
$config=Join-Path $root 'config.toml';(Get-Content config/default.toml -Raw).Replace('confirm_close_busy = true','confirm_close_busy = false')|Set-Content $config
Add-Type 'using System;using System.Text;using System.Runtime.InteropServices;public class P7Input {public delegate bool Visit(IntPtr h,IntPtr c);[DllImport("user32.dll")]static extern bool EnumWindows(Visit v,IntPtr c);[DllImport("user32.dll")]static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);[DllImport("user32.dll",CharSet=CharSet.Unicode)]static extern int GetClassNameW(IntPtr h,StringBuilder b,int n);[DllImport("user32.dll")]static extern bool PostMessageW(IntPtr h,uint m,UIntPtr w,IntPtr l);public static IntPtr Find(uint id){IntPtr result=IntPtr.Zero;EnumWindows((h,c)=>{uint p;GetWindowThreadProcessId(h,out p);var b=new StringBuilder(128);GetClassNameW(h,b,128);if(p==id&&b.ToString()=="FanoAppWindowClass")result=h;return true;},IntPtr.Zero);return result;}public static void Post(IntPtr h,uint m,uint value){if(!PostMessageW(h,m,new UIntPtr(value),IntPtr.Zero))throw new Exception("Post failed");}}'
function Read-Shared([string]$file){$s=[IO.File]::Open($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite);try{$m=[IO.MemoryStream]::new();$s.CopyTo($m);return ,$m.ToArray()}finally{$s.Dispose()}}
$raw=@();$summaries=@();$alphabet='abcdefghijklmnopqrstuvwxyz'
for($trial=0;$trial -lt $Trials;$trial++){foreach($mode in $(if($trial%2 -eq 0){@('idle','busy')}else{@('busy','idle')})){
 $stem="$mode-$trial";$trace=Join-Path $root "$stem.trace";$diag=Join-Path $root "$stem.diag.json"
 $child='--echo "'+$trace+'" '+$mode
 $line=(@('--test-hidden','--config',$config,'--profile','cmd','--shell',$probe,'--shell-args',$child,'--diag-out',$diag)|ForEach-Object{if($_ -eq $child){'"'+$_.Replace('"','\"')+'"'}else{'"'+$_+'"'}})-join ' '
 $p=Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory $bin -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root "$stem.stderr")
 try{
  $deadline=[DateTime]::UtcNow.AddSeconds(10);while((-not (Test-Path $trace) -or (Get-Item $trace).Length -lt 16) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 20}
  if(-not(Test-Path $trace)){throw 'Input helper did not start'}
  $hwnd=[P7Input]::Find($p.Id);if($hwnd -eq [IntPtr]::Zero){throw 'No test app window'}
  Start-Sleep -Milliseconds 300
  $sent=@();for($i=0;$i -lt $Samples;$i++){$char=[int][char]$alphabet[$i%$alphabet.Length];$q=[Diagnostics.Stopwatch]::GetTimestamp();[P7Input]::Post($hwnd,0x102,$char);$sent+=[pscustomobject]@{Index=$i;Char=$char;Qpc=$q};Start-Sleep -Milliseconds $IntervalMs}
  $deadline=[DateTime]::UtcNow.AddSeconds(4);while((Get-Item $trace).Length -lt (16+16*$Samples) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 10}
  $bytes=Read-Shared $trace
  if($bytes.Length -ne (16+16*$Samples) -or [Text.Encoding]::ASCII.GetString($bytes,0,8) -ne 'P7TRACE1'){throw "$stem incomplete trace"}
  $hz=[BitConverter]::ToUInt64($bytes,8);if($hz -ne [Diagnostics.Stopwatch]::Frequency){throw 'QPC frequency mismatch'}
  $trialValues=@();for($i=0;$i -lt $Samples;$i++){$offset=16+16*$i;$id=[BitConverter]::ToUInt32($bytes,$offset);$char=$bytes[$offset+4];$received=[BitConverter]::ToUInt64($bytes,$offset+8);if($id -ne $i -or $char -ne $sent[$i].Char -or $received -lt $sent[$i].Qpc){throw "$stem input ordering/clock mismatch"};$ms=($received-$sent[$i].Qpc)*1000.0/$hz;$trialValues+=$ms;$raw+=[pscustomobject]@{Mode=$mode;Trial=$trial;Index=$i;Char=$char;PostQpc=$sent[$i].Qpc;ChildReadQpc=$received;Hz=$hz;LatencyMs=$ms}}
  [P7Input]::Post($hwnd,0x10,0);if(-not $p.WaitForExit(10000) -or $p.ExitCode -ne 0){throw "$stem shutdown failed"}
  $d=Get-Content $diag -Raw|ConvertFrom-Json;if($mode -eq 'busy' -and $d.pty_out_bytes -lt 1MB){throw 'No sustained output during busy case'}
  $summaries+=[pscustomobject]@{Mode=$mode;Trial=$trial;Samples=$Samples;OutputBytes=$d.pty_out_bytes;FanoSha256=(Get-FileHash $path).Hash;ProbeSha256=(Get-FileHash $probe).Hash;Endpoint='sender QPC immediately before PostMessage(WM_CHAR) to child QPC immediately after ReadFile; includes message queue, encoding, input queue and ConPTY; excludes physical keyboard and display'}
  $raw|Export-Csv (Join-Path $root 'samples.csv');$summaries|ConvertTo-Json|Set-Content (Join-Path $root 'trials.json');Write-Output "$stem PASS samples=$Samples output=$($d.pty_out_bytes)"
 }finally{$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}
}}
