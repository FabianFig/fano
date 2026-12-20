param([string]$Exe,[string]$OutDir,[int]$Seconds=60)
$ErrorActionPreference='Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$path=(Resolve-Path -LiteralPath $Exe).Path;$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$benchBin=Join-Path $root 'bin';New-Item -ItemType Directory -Force $benchBin|Out-Null
Copy-Item $path (Join-Path $benchBin 'fano.exe');Copy-Item (Join-Path (Split-Path $path) 'ghostty-vt.dll') (Join-Path $benchBin 'ghostty-vt.dll');$path=Join-Path $benchBin 'fano.exe'
Add-Type 'using System;using System.Runtime.InteropServices;public class P7Windows {public delegate bool Visit(IntPtr h,IntPtr c);[DllImport("user32.dll")]public static extern bool EnumWindows(Visit v,IntPtr c);[DllImport("user32.dll")]public static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);[DllImport("user32.dll")]public static extern bool PostMessageW(IntPtr h,uint m,IntPtr w,IntPtr l);public static void Close(uint pid){EnumWindows((h,c)=>{uint p;GetWindowThreadProcessId(h,out p);if(p==pid)PostMessageW(h,0x10,IntPtr.Zero,IntPtr.Zero);return true;},IntPtr.Zero);}}'
$p=Start-Process -FilePath $path -ArgumentList '--test-hidden --no-config --profile cmd --shell-args "/d /q /k"' -WorkingDirectory (Split-Path $path) -WindowStyle Hidden -PassThru
$raw=[Collections.Generic.List[object]]::new()
try{
 Start-Sleep -Seconds 2
 for($i=0;$i -le $Seconds;$i++){$p.Refresh();if($p.HasExited){throw 'Early exit'};$raw.Add([pscustomobject]@{Index=$i;PrivateBytes=$p.PrivateMemorySize64;WorkingSetBytes=$p.WorkingSet64;Handles=$p.HandleCount;Threads=$p.Threads.Count;CpuSeconds=$p.TotalProcessorTime.TotalSeconds});if($i -lt $Seconds){Start-Sleep -Seconds 1}}
 [P7Windows]::Close($p.Id)
 if(-not $p.WaitForExit(10000) -or $p.ExitCode -ne 0){throw 'Hidden close failed'}
 $sorted=@($raw.PrivateBytes|Sort-Object)
 [pscustomobject]@{Seconds=$Seconds;Samples=$raw.Count;PrivateMedianBytes=$sorted[[int][Math]::Floor($sorted.Count/2)];BuildSha256=(Get-FileHash $path).Hash;NoTestScript=$true;Endpoint='Hidden app process only; OS counter samples, no foreground presentation'}|ConvertTo-Json|Set-Content (Join-Path $root 'summary.json')
 Write-Output 'PHASE7_NOSCRIPT_IDLE PASS'
}finally{$raw|Export-Csv (Join-Path $root 'samples.csv');$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}

