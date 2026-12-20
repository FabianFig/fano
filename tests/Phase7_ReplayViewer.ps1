param([string]$Exe='cache/phase7-final/ordinary/ReleaseFast/bin/fano.exe',[string]$OutDir='cache/phase7-final/replay-view')
$ErrorActionPreference='Stop';Set-Location (Join-Path $PSScriptRoot '..')
$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null;$path=(Resolve-Path $Exe).Path
function Make-Recording([string]$Name,[uint16]$Cols,[uint16]$Rows,[int]$Count,[int]$Payload){
 $file=Join-Path $root "$Name.fanocap";$stream=[IO.File]::Create($file);$writer=[IO.BinaryWriter]::new($stream)
 try{$writer.Write([Text.Encoding]::ASCII.GetBytes('FANOCAP1'));$writer.Write([uint16]1);$writer.Write([uint16]0);$writer.Write([uint64]1);$writer.Write([uint64]10000);$writer.Write([uint32]$Count);$writer.Write([uint32](($Payload+12)*$Count));$writer.Write($Cols);$writer.Write($Rows);$data=[Text.Encoding]::ASCII.GetBytes(('x'*$Payload));for($i=0;$i -lt $Count;$i++){$writer.Write([uint64]$i);$writer.Write([uint32]$Payload);$writer.Write($data)}}finally{$writer.Dispose()};return $file
}
$files=@((Make-Recording 'basic' 80 24 3 5),(Make-Recording 'maximum' 80 24 4096 116),(Make-Recording 'maximum-grid' 4096 64 1 5),(Make-Recording 'tall-grid' 2 4096 1 5))
$results=@()
foreach($file in $files){$name=[IO.Path]::GetFileNameWithoutExtension($file);$out=Join-Path $root "$name.stdout";$err=Join-Path $root "$name.stderr";$line=(@('--view-capture',$file,'--test-hidden','--replay-view-test')|ForEach-Object{'"'+$_+'"'})-join ' '
 $watch=[Diagnostics.Stopwatch]::StartNew();$p=Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory (Split-Path $path) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
 try{if(-not $p.WaitForExit(25000)){throw "$name timeout"};if($p.ExitCode -ne 0 -or -not (Get-Content $out -Raw).Contains('REPLAY_VIEW_TEST PASS')){throw "$name failed: $(Get-Content $err -Raw)"};$children=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)");if($children.Count){throw 'Replay created a child process'};$results+=[pscustomobject]@{Name=$name;Exit=$p.ExitCode;WallMs=$watch.Elapsed.TotalMilliseconds;ChildProcesses=$children.Count;Bytes=(Get-Item $file).Length;Sha256=(Get-FileHash $path).Hash}}finally{$p.Refresh();if(-not $p.HasExited){& taskkill.exe /PID $p.Id /T /F|Out-Null};$p.Dispose()}
}
$bad=[IO.File]::ReadAllBytes($files[0]);$bad[8]=2;$badPath=Join-Path $root 'bad-version.fanocap';[IO.File]::WriteAllBytes($badPath,$bad)
$line=(@('--view-capture',$badPath,'--test-hidden','--replay-view-test')|ForEach-Object{'"'+$_+'"'})-join ' '
$p=Start-Process -FilePath $path -ArgumentList $line -WindowStyle Hidden -PassThru -Wait -RedirectStandardError (Join-Path $root 'invalid.stderr')
if($p.ExitCode -eq 0){throw 'Malformed replay accepted'}
$results|ConvertTo-Json|Set-Content (Join-Path $root 'results.json')
Write-Output 'PHASE7_VIEWER PASS basic/maximum/maximum-grid/tall-grid invalid-input recovery timers input-isolation no-children'
