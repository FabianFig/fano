param(
    [int]$SamplesPerTrial = 64,
    [int]$MeasuredTrials = 5,
    [int]$IntervalMs = 20,
    [string]$OnlyCase = '',
    [string]$OutDir = 'cache/phase5-input-latency',
    [string]$OrdinaryPath = '',
    [string]$CandidatePath = '',
    [string]$AppWorkingDirectory = '',
    [ValidateSet('same-desktop-wm-char')][string]$InputMethod = 'same-desktop-wm-char',
    [ValidateSet('inbox','preview')][string]$Backend = 'preview',
    [switch]$StartupOnly,
    [switch]$SameDesktopProbe
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$root = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$childPath = Join-Path $root 'probe.ps1'
$off = Join-Path $root 'graphics-off.toml'
$on = Join-Path $root 'graphics-on.toml'

$child = @'
param([ValidateSet('Listen','Traffic')][string]$Mode='Listen', [string]$TracePath='', [string]$ReadyPath='', [string]$StopPath='', [string]$StatusPath='', [string]$AttemptPath='', [string]$CleanupPath='', [int]$Seconds=24, [switch]$Graphics, [switch]$Ack)
$ErrorActionPreference='Stop'
Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Runtime.InteropServices;
public static class P5InputConsole {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern IntPtr CreateFile(string name,uint access,uint share,IntPtr security,uint disposition,uint flags,IntPtr template);
  [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint mode);
  [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint mode);
  [DllImport("kernel32.dll")] static extern bool ReadFile(IntPtr h, byte[] data, uint count, out uint read, IntPtr overlapped);
  [DllImport("kernel32.dll")] static extern bool WriteFile(IntPtr h, byte[] data, uint count, out uint written, IntPtr overlapped);
  [DllImport("kernel32.dll")] static extern bool FlushConsoleInputBuffer(IntPtr h);
  static readonly object Gate = new object();
  static readonly IntPtr Input = CreateFile("CONIN$",0xc0000000,3,IntPtr.Zero,3,0,IntPtr.Zero);
  static readonly IntPtr Output = CreateFile("CONOUT$",0xc0000000,3,IntPtr.Zero,3,0,IntPtr.Zero);
  static bool WriteRaw(byte[] b) { uint n; return Output != new IntPtr(-1) && WriteFile(Output,b,(uint)b.Length,out n,IntPtr.Zero) && n==b.Length; }
  public static bool DisableEcho() { uint m; return Input != new IntPtr(-1) && GetConsoleMode(Input,out m) && SetConsoleMode(Input,m & ~6u); }
  public static int ReadByte(byte[] b) { uint n; return Input != new IntPtr(-1) && ReadFile(Input,b,1,out n,IntPtr.Zero) ? (int)n : 0; }
  public static void WriteText(string s) { var b=Encoding.UTF8.GetBytes(s); lock(Gate) { if(!WriteRaw(b)) throw new IOException("CONOUT$ write failed"); } }
  public static void DrainAvailable() { if(Input != new IntPtr(-1)) FlushConsoleInputBuffer(Input); }
  public static Thread StartInputCapture(string path) { var t=new Thread(()=> { var b=new byte[1]; int ordinal=0; bool inResponse=false; while(true) { uint n; if(!ReadFile(Input,b,1,out n,IntPtr.Zero) || n==0) break; byte v=b[0]; if(inResponse) { if(v==0x5c) inResponse=false; continue; } if(v==0x1b) { inResponse=true; continue; } if((v>=0x61&&v<=0x7a)||(v>=0x30&&v<=0x39)) { long q=Stopwatch.GetTimestamp(); ordinal++; File.AppendAllText(path,ordinal+","+v+","+q+"\n",Encoding.ASCII); } } }); t.IsBackground=true; t.Start(); return t; }
}
"@

$esc=[char]27; $st="$esc\"
$tx="${esc}_Ga=T,i=4,p=4,s=1,v=1,C=1;/4AAQA==$st"
$replace="${esc}_Ga=T,i=4,p=4,s=1,v=1,C=1;/4AAQA==$st"
$delete="${esc}_Ga=d,d=I,i=4,q=2$st"
$packet=$tx+$replace+$delete

if($Mode -eq 'Traffic') {
  if(-not [P5InputConsole]::DisableEcho()) { throw 'Could not configure acknowledgement input' }
  [IO.File]::WriteAllText($ReadyPath,[string]$PID,[Text.Encoding]::ASCII)
  Write-Output 'P5_TRAFFIC_READY'
  $pause=if($Ack){0}else{10}; $cycles=0; $attempts=0; $sw=[Diagnostics.Stopwatch]::StartNew()
  if($Ack) {
    # Match the existing application flood regression: 33 reply-producing
    # queries exceed the 32-entry ordered-reply capacity while PTY replies are
    # held. Keep this independent child alive until the parent ends the sample.
    $seed=[byte[]]::new(1); $seedWait=[Diagnostics.Stopwatch]::StartNew()
    while($seedWait.ElapsedMilliseconds -lt 10000) {
      if([P5InputConsole]::ReadByte($seed) -eq 1) { break }
      Start-Sleep -Milliseconds 10
    }
    if($seed[0] -ne 63) { throw 'Expected the application reply-gate seed before the query burst' }
    Write-Output 'P5_ACK_BURST_STARTED'
    $query="${esc}_Ga=q,i=31,s=1,v=1;/4AAQA==$st"
    [P5InputConsole]::WriteText(($query * 33) -join '')
    [IO.File]::WriteAllText($AttemptPath,'33',[Text.Encoding]::ASCII)
    while($sw.ElapsedMilliseconds -lt ($Seconds*1000) -and -not [IO.File]::Exists($StopPath)) { Start-Sleep -Milliseconds 50 }
    [IO.File]::WriteAllText($StatusPath,'1',[Text.Encoding]::ASCII)
    exit 0
  }
  while($sw.ElapsedMilliseconds -lt ($Seconds*1000) -and -not [IO.File]::Exists($StopPath)) {
    $attempts++; [IO.File]::WriteAllText($AttemptPath,[string]$attempts,[Text.Encoding]::ASCII)
    [P5InputConsole]::WriteText($tx); Start-Sleep -Milliseconds 20
    [P5InputConsole]::WriteText($replace); Start-Sleep -Milliseconds 20
    [P5InputConsole]::WriteText($delete); $cycles++
    if(-not $Ack) { [P5InputConsole]::DrainAvailable() }
    [IO.File]::WriteAllText($StatusPath,[string]$cycles,[Text.Encoding]::ASCII)
    if($pause -gt 0) { Start-Sleep -Milliseconds $pause }
  }
  if(-not $Ack) {
    # Repeat the idempotent delete after the bounded traffic interval so the
    # app can account for zero retained resources before its shutdown snapshot.
    [P5InputConsole]::WriteText($delete)
    [IO.File]::WriteAllText($CleanupPath,'final-delete-sent',[Text.Encoding]::ASCII)
  }
  [IO.File]::WriteAllText($StatusPath,[string]$cycles,[Text.Encoding]::ASCII)
  exit 0
}

if(-not [P5InputConsole]::DisableEcho()) { throw 'Could not configure raw console input' }
[IO.File]::WriteAllText("$ReadyPath.identity",("TERM_PROGRAM=$env:TERM_PROGRAM`nTERM_PROGRAM_VERSION=$env:TERM_PROGRAM_VERSION"),[Text.Encoding]::ASCII)
if($Graphics) {
  [IO.File]::WriteAllText($StatusPath,'0',[Text.Encoding]::ASCII)
  $reader=[P5InputConsole]::StartInputCapture($TracePath)
  [IO.File]::WriteAllText($ReadyPath,[string]$PID,[Text.Encoding]::ASCII)
  Write-Output 'P5_LISTENER_READY'
  $cycles=0; $sw=[Diagnostics.Stopwatch]::StartNew()
  while($sw.ElapsedMilliseconds -lt ($Seconds*1000) -and -not [IO.File]::Exists($StopPath)) {
    [P5InputConsole]::WriteText($tx); Start-Sleep -Milliseconds 20
    [P5InputConsole]::WriteText($replace); Start-Sleep -Milliseconds 20
    [P5InputConsole]::WriteText($delete); $cycles++
    [IO.File]::WriteAllText($StatusPath,[string]$cycles,[Text.Encoding]::ASCII)
    Start-Sleep -Milliseconds 10
  }
  [IO.File]::WriteAllText($StatusPath,[string]$cycles,[Text.Encoding]::ASCII)
  $reader.Join()
  exit 0
}
[IO.File]::WriteAllText($ReadyPath,[string]$PID,[Text.Encoding]::ASCII)
Write-Output 'P5_LISTENER_READY'
$buffer=[byte[]]::new(1); $ordinal=0; $inResponse=$false
while([P5InputConsole]::ReadByte($buffer) -eq 1) {
  $byte=$buffer[0]
  if($inResponse) { if($byte -eq 0x5c) { $inResponse=$false }; continue }
  if($byte -eq 0x1b) { $inResponse=$true; continue }
  if(($byte -ge 0x61 -and $byte -le 0x7a) -or ($byte -ge 0x30 -and $byte -le 0x39)) { $received=[Diagnostics.Stopwatch]::GetTimestamp(); $ordinal++; [IO.File]::AppendAllText($TracePath,"$ordinal,$byte,$received`n",[Text.Encoding]::ASCII) }
}
'@
Set-Content -LiteralPath $childPath -Value $child -Encoding UTF8

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class P5WindowInput {
  delegate bool EnumProc(IntPtr hwnd, IntPtr data);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateDesktopW(string name, string device, IntPtr devmode, uint flags, uint access, IntPtr security);
  [DllImport("user32.dll", SetLastError=true)] static extern bool CloseDesktop(IntPtr desktop);
  [DllImport("user32.dll")] static extern bool EnumDesktopWindows(IntPtr desktop, EnumProc cb, IntPtr data);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr data);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassNameW(IntPtr hwnd,StringBuilder name,int capacity);
  [DllImport("user32.dll", EntryPoint="PostMessageW")] static extern bool Post(IntPtr hwnd, uint msg, UIntPtr w, IntPtr l);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct STARTUPINFO {
    public uint cb; public string reserved; public string desktop; public string title;
    public uint x,y,xSize,ySize,xCountChars,yCountChars,fillAttribute,flags;
    public ushort showWindow,reserved2; public IntPtr reservedPtr,stdInput,stdOutput,stdError;
  }
  [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr process,thread; public uint processId,threadId; }
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool CreateProcessW(string app,StringBuilder cmd,IntPtr processSec,IntPtr threadSec,bool inherit,uint flags,IntPtr environment,string cwd,ref STARTUPINFO startup,out PROCESS_INFORMATION info);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access,bool inherit,uint pid);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr process,out uint code);
  static readonly Dictionary<string,IntPtr> Desktops = new Dictionary<string,IntPtr>();
  static readonly Dictionary<uint,IntPtr> AppProcesses = new Dictionary<uint,IntPtr>();
  public static uint StartOnDesktop(string app,string args,string cwd,string desktopName) {
    IntPtr desktop=IntPtr.Zero;
    if(desktopName!=null) {
      desktop=CreateDesktopW(desktopName,null,IntPtr.Zero,0,0x01ff,IntPtr.Zero);
      if(desktop==IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(),"CreateDesktopW failed");
      Desktops.Add(desktopName,desktop);
    }
    var si=new STARTUPINFO(); si.cb=(uint)Marshal.SizeOf(typeof(STARTUPINFO)); si.desktop=desktopName;
    var cmd=new StringBuilder("\""+app+"\" "+args);
    PROCESS_INFORMATION pi;
    if(!CreateProcessW(app,cmd,IntPtr.Zero,IntPtr.Zero,false,0,IntPtr.Zero,cwd,ref si,out pi)) { int e=Marshal.GetLastWin32Error(); if(desktopName!=null)CloseDesktopByName(desktopName); throw new System.ComponentModel.Win32Exception(e,"CreateProcessW failed"); }
    CloseHandle(pi.thread); AppProcesses.Add(pi.processId,pi.process); return pi.processId;
  }
  public static uint StartOnNamedDesktop(string app,string args,string cwd,string desktopName) {
    var si=new STARTUPINFO(); si.cb=(uint)Marshal.SizeOf(typeof(STARTUPINFO)); si.desktop=desktopName;
    var cmd=new StringBuilder("\""+app+"\" "+args); PROCESS_INFORMATION pi;
    if(!CreateProcessW(app,cmd,IntPtr.Zero,IntPtr.Zero,false,0,IntPtr.Zero,cwd,ref si,out pi)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(),"CreateProcessW on existing test desktop failed");
    CloseHandle(pi.thread); CloseHandle(pi.process); return pi.processId;
  }
  public static void CloseDesktopByName(string name) { IntPtr d; if(Desktops.TryGetValue(name,out d)){CloseDesktop(d);Desktops.Remove(name);} }
  public static bool TryGetExitCode(uint pid,out uint code) { IntPtr h=OpenProcess(0x1000,false,pid); if(h==IntPtr.Zero){code=0;return false;} bool ok=GetExitCodeProcess(h,out code);CloseHandle(h);return ok; }
  public static IntPtr Find(uint wanted,string desktopName) { IntPtr found=IntPtr.Zero,d; EnumProc cb=(h,data)=>{ uint p; GetWindowThreadProcessId(h,out p); var cn=new StringBuilder(128); GetClassNameW(h,cn,cn.Capacity); if(p==wanted && cn.ToString()=="FanoAppWindowClass"){found=h;return false;}return true;}; if(desktopName==null)EnumWindows(cb,IntPtr.Zero); else if(Desktops.TryGetValue(desktopName,out d))EnumDesktopWindows(d,cb,IntPtr.Zero); return found; }
  public static bool SendChar(IntPtr h,char c) { return Post(h,0x0102,new UIntPtr(c),IntPtr.Zero); }
  public static bool Close(IntPtr h) { return Post(h,0x0010,UIntPtr.Zero,IntPtr.Zero); }
  public static uint ExitCode(uint pid) { IntPtr h; if(!AppProcesses.TryGetValue(pid,out h)) throw new InvalidOperationException("missing application process handle"); uint code; if(!GetExitCodeProcess(h,out code)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(),"GetExitCodeProcess failed"); return code; }
  public static void CloseAppHandle(uint pid) { IntPtr h; if(AppProcesses.TryGetValue(pid,out h)){AppProcesses.Remove(pid);CloseHandle(h);} }
}
'@

$sameDesktopSender = @'
param([long]$Window,[string]$TracePath,[string]$ReadyPath,[string]$DonePath,[int]$Count=8,[int]$IntervalMs=15,[int]$BlockSize=64)
$ErrorActionPreference='Stop'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class P5SameDesktopPost {
  [DllImport("user32.dll", EntryPoint="PostMessageW", SetLastError=true)] static extern bool Post(IntPtr hwnd,uint msg,UIntPtr w,IntPtr l);
  public static void Send(long hwnd,char c) { if(!Post(new IntPtr(hwnd),0x0102,new UIntPtr(c),IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(),"PostMessageW failed"); }
}
"@
[IO.File]::WriteAllText($ReadyPath,[string]$PID,[Text.Encoding]::ASCII)
$frequency=[Diagnostics.Stopwatch]::Frequency; $alphabet='abcdefghijklmnopqrstuvwxyz0123456789'; $origin=[Diagnostics.Stopwatch]::GetTimestamp(); $rows=[Collections.Generic.List[string]]::new()
for($i=0;$i -lt $Count;$i++) {
  $due=$origin+[long]($i*$IntervalMs*$frequency/1000)
  while([Diagnostics.Stopwatch]::GetTimestamp() -lt $due) { Start-Sleep -Milliseconds 1 }
  $c=$alphabet[$i%$alphabet.Length]; $q=[Diagnostics.Stopwatch]::GetTimestamp(); [P5SameDesktopPost]::Send($Window,$c)
  $block=if($i -lt $BlockSize){0}else{[int][Math]::Ceiling(($i-$BlockSize+1)/$BlockSize)}
  $rows.Add("$($i+1),$([int][char]$c),$q,$block")
}
[IO.File]::WriteAllLines($TracePath,$rows,[Text.Encoding]::ASCII)
[IO.File]::WriteAllText($DonePath,'done',[Text.Encoding]::ASCII)
exit 0
'@
$senderPath=Join-Path $root 'same-desktop-sender.ps1'
Set-Content -LiteralPath $senderPath -Value $sameDesktopSender -Encoding UTF8

function Format-WinArgs([string[]]$Items) {
    ($Items | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
}
function Wait-File([string]$Path, [int]$TimeoutMs, [System.Diagnostics.Process]$Proc) {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    while($watch.ElapsedMilliseconds -lt $TimeoutMs) {
        if(Test-Path -LiteralPath $Path) { return [int](Get-Content -LiteralPath $Path -Raw) }
        $Proc.Refresh(); if($Proc.HasExited) { throw "terminal exited before ready (code $($Proc.ExitCode))" }
        Start-Sleep -Milliseconds 25
    }
    throw "Timed out waiting for $Path"
}
function Get-ProcessOrNull([int]$Id) { try { Get-Process -Id $Id -ErrorAction Stop } catch { $null } }
function Quantile([double[]]$Values,[double]$P) { $s=@($Values|Sort-Object); $s[[Math]::Max(0,[Math]::Ceiling($P*$s.Count)-1)] }

$pwsh=(Get-Command pwsh.exe -ErrorAction Stop).Source
$ordinary=if($OrdinaryPath){(Resolve-Path $OrdinaryPath).Path}else{(Resolve-Path 'build/release-fast/bin/fano.exe').Path}
$candidate=if($CandidatePath){(Resolve-Path $CandidatePath).Path}else{(Resolve-Path 'build/candidate/release-fast/bin/fano-gfx.exe').Path}
$cases=@(
  @{Name='ordinary';Path=$ordinary;Config=$off;Graphics=$false;Secondary=''},
  @{Name='candidate_disabled';Path=$candidate;Config=$off;Graphics=$false;Secondary=''},
  @{Name='candidate_enabled_unused';Path=$candidate;Config=$on;Graphics=$false;Secondary=''},
  @{Name='candidate_same_session_image_cycles';Path=$candidate;Config=$on;Graphics=$true;Secondary=''},
  @{Name='candidate_other_session_graphics';Path=$candidate;Config=$on;Graphics=$false;Secondary='graphics'},
  @{Name='candidate_other_session_ack_backpressure';Path=$candidate;Config=$on;Graphics=$false;Secondary='ack'}
)
if($OnlyCase) { $selected=@($OnlyCase -split ','); $cases=@($cases | Where-Object Name -in $selected); if(-not $cases.Count) { throw "Unknown case: $OnlyCase" } }
$results=[Collections.Generic.List[object]]::new()
$activeProc=$null; $activeWindow=[IntPtr]::Zero; $activeTrafficPid=0; $activeStopPath=$null; $activeDesktopName=$null
trap {
  $failure=$_.Exception.ToString()
  [Console]::Error.WriteLine($failure)
  if($activeStopPath) { [IO.File]::WriteAllText($activeStopPath,'stop',[Text.Encoding]::ASCII) }
  if($activeWindow -is [IntPtr] -and $activeWindow -ne [IntPtr]::Zero) { [void][P5WindowInput]::Close($activeWindow) }
  if($activeProc) {
    $activeProc.Refresh()
    if(-not $activeProc.HasExited) {
      $waitStop=[Diagnostics.Stopwatch]::StartNew()
      while($waitStop.ElapsedMilliseconds -lt 3000) { $activeProc.Refresh(); if($activeProc.HasExited){break}; Start-Sleep -Milliseconds 50 }
      $activeProc.Refresh(); if(-not $activeProc.HasExited) { Stop-Process -Id $activeProc.Id -Force -ErrorAction SilentlyContinue }
    }
    [P5WindowInput]::CloseAppHandle([uint32]$activeProc.Id)
  }
  if($activeTrafficPid -and (Get-ProcessOrNull $activeTrafficPid)) { Stop-Process -Id $activeTrafficPid -Force -ErrorAction SilentlyContinue }
  if($activeDesktopName) { [P5WindowInput]::CloseDesktopByName($activeDesktopName) }
  exit 1
}
$frequency=[Diagnostics.Stopwatch]::Frequency
$periodTicks=[long]($frequency*$IntervalMs/1000)
$totalBlocks=$MeasuredTrials+1
$runDurationMs=30000

foreach($case in $cases) {
  $tag=$case.Name
  $desktopName="P5-$tag-$PID"
  $ready=Join-Path $root "$tag-listener.ready"
  $identityPath="$ready.identity"
  $trafficReady=Join-Path $root "$tag-traffic.ready"
  $stopTraffic=Join-Path $root "$tag-stop-traffic"
  $trafficStatus=Join-Path $root "$tag-traffic-status"
  $trafficAttempts=Join-Path $root "$tag-traffic-attempts"
  $trafficCleanup=Join-Path $root "$tag-traffic-cleanup.txt"
  $trace=Join-Path $root "$tag-input.csv"
  $diag=Join-Path $root "$tag-diag.json"
  $script=Join-Path $root "$tag.script"
  $trafficError=Join-Path $root "$tag-traffic.stderr"
  $ackArmed=Join-Path $root "$tag-ack-armed.json"
  $pressurePassed=Join-Path $root "$tag-pressure-passed.txt"
  $pressureEnd=Join-Path $root "$tag-pressure-end.txt"
  $releasePassed=Join-Path $root "$tag-release-passed.txt"
  $sameDesktopReady=Join-Path $root "$tag-sender.ready"
  $sameDesktopSent=Join-Path $root "$tag-sender.csv"
  $sameDesktopDone=Join-Path $root "$tag-sender.done"
  Remove-Item -LiteralPath @($ready,$identityPath,$trafficReady,$trace,$diag,$stopTraffic,$trafficStatus,$trafficAttempts,$trafficCleanup,$trafficError,$pressurePassed,$pressureEnd,$releasePassed,$sameDesktopReady,$sameDesktopSent,$sameDesktopDone,$ackArmed) -Force -ErrorAction SilentlyContinue
  $profileArgs=@('-NoLogo','-NoProfile','-File',$childPath,'-Mode','Listen','-TracePath',$trace,'-ReadyPath',$ready,'-StopPath',$stopTraffic,'-StatusPath',$trafficStatus)
  if($case.Graphics) { $profileArgs+= '-Graphics' }
  $profileArgText=($profileArgs | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) -join ', '
  $graphicsEnabled=if($case.Config -eq $on){'true'}else{'false'}
  $profileConfig=@('default_profile = "listener"','[graphics]',"enabled = $graphicsEnabled",'[profiles.listener]','shell = "pwsh.exe"',"args = [$profileArgText]",'[profiles.cmd]','shell = "cmd.exe"','args = ["/d", "/q", "/k", "echo P5_CMD_READY"]')
  $profileConfig | Set-Content -LiteralPath $case.Config -Encoding ASCII
  $testLines=[Collections.Generic.List[string]]::new()
  if($case.Secondary) {
    $ackArg=if($case.Secondary -eq 'ack'){' -Ack'}else{''}
    $command='pwsh.exe -NoLogo -NoProfile -File "{0}" -Mode Traffic -ReadyPath "{1}" -StopPath "{2}" -StatusPath "{3}" -AttemptPath "{4}" -CleanupPath "{5}" -Seconds {6}{7}' -f $childPath,$trafficReady,$stopTraffic,$trafficStatus,$trafficAttempts,$trafficCleanup,[Math]::Ceiling($runDurationMs/1000),$ackArg
    $trafficBatch=Join-Path $root "$tag-traffic.cmd"
    @('@echo off',$command) | Set-Content -LiteralPath $trafficBatch -Encoding ASCII
    $testLines.Add('new_tab_profile cmd')
    $testLines.Add('wait_text_strict P5_CMD_READY 12000')
    $testLines.Add("type call `"$trafficBatch`" 2`>`"$trafficError`"")
    $testLines.Add('enter')
    $testLines.Add('wait_text_strict P5_TRAFFIC_READY 12000')
    if($case.Secondary -eq 'ack') {
      # Let CMD launch and publish readiness before admitting the seed reply;
      # otherwise its protocol bytes can prefix the command still at the prompt.
      $testLines.Add('exec_action select_tab_2')
      $testLines.Add('test_kitty_flood_start')
      $testLines.Add('wait_text_strict P5_ACK_BURST_STARTED 12000')
      $testLines.Add('wait_ms 500')
      $testLines.Add('exec_action select_tab_2')
      $testLines.Add('test_kitty_flood_full')
      $testLines.Add("snapshot $pressurePassed")
    }
    $testLines.Add('wait_ms 300')
    $testLines.Add('exec_action select_tab_1')
    $testLines.Add('wait_text_strict P5_LISTENER_READY 5000')
  }
  if($StartupOnly) {
    $testLines.Add('wait_text_strict P5_LISTENER_READY 12000')
    if($SameDesktopProbe) { $testLines.Add('wait_ms 3000') }
    else { foreach($probeChar in @('0061','0062','0063','0030','0031','0032','0078','0079')) { $testLines.Add("wm_char_u16 $probeChar") }; $testLines.Add('wait_ms 250') }
  } else {
    $scriptTailMs=[Math]::Ceiling(($SamplesPerTrial*($MeasuredTrials+1)*$IntervalMs)+9000+$(if($case.Secondary -eq 'ack'){2000}else{0}))
    for($waitIndex=0;$waitIndex -lt [Math]::Ceiling($scriptTailMs/100);$waitIndex++) { $testLines.Add('wait_ms 100') }
    if($case.Secondary -eq 'ack') {
      $testLines.Add('exec_action select_tab_2')
      $testLines.Add('test_kitty_flood_full')
      $testLines.Add("snapshot $pressureEnd")
      $testLines.Add('test_kitty_release')
      $testLines.Add("snapshot $releasePassed")
    }
  }
  $testLines.Add('quit')
  Set-Content -LiteralPath $script -Value $testLines -Encoding ASCII

  $args=Format-WinArgs @('--config',$case.Config,'--profile','listener','--conpty',$Backend,'--test-script',$script,'--diag-out',$diag,'--opaque-fallback','--width','800','--height','660')
  $appCwd=if($AppWorkingDirectory){(Resolve-Path $AppWorkingDirectory).Path}else{Split-Path $case.Path}
  $appPid=[P5WindowInput]::StartOnDesktop($case.Path,$args,$appCwd,$desktopName)
  $proc=[Diagnostics.Process]::GetProcessById([int]$appPid)
  $activeDesktopName=$desktopName
  $activeProc=$proc; $activeStopPath=$stopTraffic
  $listenerPid=Wait-File $ready 12000 $proc
  $versionOutput=(& $case.Path --version 2>&1 | Out-String).Trim()
  if($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '^Fano ') { throw "$tag executable identity/version check failed: $versionOutput" }
  $expectedChildVersion=$versionOutput -replace '^Fano ','' -replace ' \(experimental graphics (?:candidate|build)\)$',''
  $childIdentity=Get-Content -LiteralPath $identityPath
  if($childIdentity.Count -lt 2 -or $childIdentity[0] -ne 'TERM_PROGRAM=fano' -or $childIdentity[1] -ne "TERM_PROGRAM_VERSION=$expectedChildVersion") { throw "$tag child TERM_PROGRAM identity mismatch: $($childIdentity -join ';')" }
  $listenerInfo=Get-CimInstance Win32_Process -Filter "ProcessId = $listenerPid"
  if(-not $listenerInfo) { throw "$tag listener process $listenerPid disappeared before identity check" }
  if($case.Graphics -and $listenerInfo.CommandLine -notmatch '(?i)(^|\s)-Graphics(\s|$)') { throw "$tag graphics child launch arguments omitted -Graphics: $($listenerInfo.CommandLine)" }
  if($case.Graphics -and $listenerInfo.CommandLine -notmatch '(?i)(^|\s)-Graphics(\s|$)') { throw "$tag graphics child launch arguments omitted -Graphics: $($listenerInfo.CommandLine)" }
  if($case.Graphics) {
    $cycleWait=[Diagnostics.Stopwatch]::StartNew()
    while($cycleWait.ElapsedMilliseconds -lt 8000 -and ((-not (Test-Path -LiteralPath $trafficStatus)) -or [int](Get-Content $trafficStatus -Raw) -lt 1)) { $proc.Refresh(); if($proc.HasExited){break}; Start-Sleep -Milliseconds 25 }
    if((-not (Test-Path -LiteralPath $trafficStatus)) -or [int](Get-Content $trafficStatus -Raw) -lt 1) { throw "$tag graphics child made no cycle progress despite the -Graphics launch argument" }
  }
  if($case.Secondary) {
    if(-not $listenerInfo -or $listenerInfo.CommandLine -notmatch 'probe\.ps1.*-Mode Listen') { throw "$tag unexpected listener child: $($listenerInfo.CommandLine)" }
  }
  $window=[P5WindowInput]::Find([uint32]$proc.Id,$desktopName)
  $activeWindow=$window
  if($window -eq [IntPtr]::Zero) { throw "No visible application window for $tag" }
  if($StartupOnly) {
    if($SameDesktopProbe) {
      $senderArgs=Format-WinArgs @('-NoLogo','-NoProfile','-NonInteractive','-File',$senderPath,'-Window',([string]$window.ToInt64()),'-TracePath',$sameDesktopSent,'-ReadyPath',$sameDesktopReady,'-DonePath',$sameDesktopDone)
      $senderPid=[P5WindowInput]::StartOnNamedDesktop($pwsh,$senderArgs,(Split-Path $pwsh),$desktopName)
      $activeTrafficPid=[int]$senderPid
      $senderProc=[Diagnostics.Process]::GetProcessById([int]$senderPid)
      $null=Wait-File $sameDesktopReady 5000 $proc
      $senderWait=[Diagnostics.Stopwatch]::StartNew()
      while($senderWait.ElapsedMilliseconds -lt 5000 -and -not (Test-Path -LiteralPath $sameDesktopDone)) {
        $senderProc.Refresh(); if($senderProc.HasExited) { break }; Start-Sleep -Milliseconds 10
      }
      if(-not (Test-Path -LiteralPath $sameDesktopDone)) { throw "$tag same-desktop sender did not finish (pid=$senderPid, exit=$($senderProc.ExitCode))" }
      $senderProc.Refresh()
      if(-not $senderProc.HasExited) { Stop-Process -Id $senderPid -Force -ErrorAction SilentlyContinue; $senderProc.WaitForExit(3000) | Out-Null }
      $senderProc.Refresh()
      if(-not $senderProc.HasExited) { throw "$tag same-desktop sender cleanup failed (pid=$senderPid)" }
      $sentChars=@(Get-Content -LiteralPath $sameDesktopSent | ForEach-Object { [byte](($_.Split(','))[1]) })
      if($sentChars.Count -ne 8 -or [Text.Encoding]::ASCII.GetString($sentChars) -ne 'abcdefgh') { throw "$tag same-desktop sender trace invalid" }
      $activeTrafficPid=0
    }
    if(-not $proc.WaitForExit(10000)) { [void][P5WindowInput]::Close($window); throw "$tag staged startup did not shut down after its test script" }
    $activeProc=$null; $activeWindow=[IntPtr]::Zero; $activeStopPath=$null
    if(-not (Test-Path -LiteralPath $diag)) { throw "$tag staged startup produced no diagnostics" }
    $startupDiag=Get-Content -LiteralPath $diag -Raw | ConvertFrom-Json
    $expectedGraphicsEnabled=[bool]($case.Graphics -or $case.Config -eq $on)
    if($startupDiag.session_count -ne 1 -or $startupDiag.child_exit_code -ne 0 -or $startupDiag.conpty_backend -ne $Backend -or [bool]$startupDiag.graphics.runtime_enabled -ne $expectedGraphicsEnabled) { throw "$tag staged startup diagnostics mismatch: $($startupDiag | ConvertTo-Json -Compress)" }
    if(-not (Test-Path -LiteralPath $trace)) { throw "$tag WM_CHAR probe produced no child trace" }
    $startupBytes=@(Get-Content -LiteralPath $trace | ForEach-Object { [byte](($_.Split(','))[1]) })
    if($startupBytes.Count -ne 8 -or [Text.Encoding]::ASCII.GetString($startupBytes) -ne $(if($SameDesktopProbe){'abcdefgh'}else{'abc012xy'})) { throw "$tag in-app WM_CHAR probe mismatch: count=$($startupBytes.Count), bytes=$([Text.Encoding]::ASCII.GetString($startupBytes))" }
    $startupExitCode=[P5WindowInput]::ExitCode([uint32]$proc.Id)
    [P5WindowInput]::CloseAppHandle([uint32]$proc.Id)
    if($startupExitCode -ne 0) { throw "$tag startup exit=$startupExitCode" }
    [P5WindowInput]::CloseDesktopByName($desktopName); $activeDesktopName=$null
    $proc.Dispose()
    continue
  }
  $trafficPid=0
  if($case.Secondary) {
    try { $trafficPid=Wait-File $trafficReady 12000 $proc }
    catch { $stderr=if(Test-Path $trafficError){Get-Content $trafficError -Raw}else{'(no child stderr captured)'}; throw "$tag secondary startup failed: $($_.Exception.Message); $stderr" }
    if($trafficPid -eq $listenerPid) { throw "$tag children unexpectedly share a PID" }
    $trafficProcInfo=Get-CimInstance Win32_Process -Filter "ProcessId = $trafficPid"
    if(-not $trafficProcInfo -or $trafficProcInfo.CommandLine -notmatch 'probe\.ps1.*-Mode Traffic') { throw "$tag unexpected traffic child: $($trafficProcInfo.CommandLine)" }
    $activeTrafficPid=$trafficPid
  }
  if($case.Secondary -eq 'ack') {
    $pressureWait=[Diagnostics.Stopwatch]::StartNew()
    while($pressureWait.ElapsedMilliseconds -lt 8000 -and -not (Test-Path -LiteralPath $pressurePassed)) { $proc.Refresh(); if($proc.HasExited){break}; Start-Sleep -Milliseconds 25 }
    if(-not (Test-Path -LiteralPath $pressurePassed) -or -not (Select-String -LiteralPath $pressurePassed -Pattern 'P5_TRAFFIC_READY' -Quiet)) { throw "$tag app did not confirm its reply-capacity wait after the secondary traffic child started" }
  } elseif($case.Secondary -eq 'graphics') {
    $trafficWait=[Diagnostics.Stopwatch]::StartNew()
    while($trafficWait.ElapsedMilliseconds -lt 8000 -and ((-not (Test-Path -LiteralPath $trafficStatus)) -or [int](Get-Content $trafficStatus -Raw) -lt 1)) { $proc.Refresh(); if($proc.HasExited){break}; Start-Sleep -Milliseconds 25 }
    if((-not (Test-Path -LiteralPath $trafficStatus)) -or [int](Get-Content $trafficStatus -Raw) -lt 1) { throw "$tag secondary graphics child produced no completed traffic cycle" }
  }
  # Let initial font/device setup and the first frames settle before warming input.
  Start-Sleep -Seconds 4
  $proc.Refresh(); if($proc.HasExited) { throw "$tag application exited during warm-up" }
  if($trafficPid -and -not (Get-ProcessOrNull $trafficPid)) { throw "$tag traffic child exited before measurement" }
  $proc.Refresh()
  $startAppCpu=$proc.TotalProcessorTime.TotalMilliseconds
  $listener=Get-ProcessOrNull $listenerPid
  $startChildCpu=if($listener){$listener.TotalProcessorTime.TotalMilliseconds}else{0.0}
  $trafficChild=if($trafficPid){Get-ProcessOrNull $trafficPid}else{$null}
  $startTrafficChildCpu=if($trafficChild){$trafficChild.TotalProcessorTime.TotalMilliseconds}else{0.0}
  $trafficCyclesAtStart=if($trafficStatus -and (Test-Path $trafficStatus)){[int](Get-Content $trafficStatus -Raw)}else{0}
  $trafficAttemptsAtStart=if(Test-Path $trafficAttempts){[int](Get-Content $trafficAttempts -Raw)}else{0}
  $peakPrivate=$proc.PrivateMemorySize64; $peakWorking=$proc.WorkingSet64
  $trafficPeakPrivate=if($trafficChild){$trafficChild.PrivateMemorySize64}else{0}
  $trafficPeakWorking=if($trafficChild){$trafficChild.WorkingSet64}else{0}
  $nextMemorySample=[Diagnostics.Stopwatch]::GetTimestamp()
  $sent=[Collections.Generic.List[object]]::new()
  $sampleCount=$SamplesPerTrial*$totalBlocks
  $senderArgs=Format-WinArgs @('-NoLogo','-NoProfile','-NonInteractive','-File',$senderPath,'-Window',([string]$window.ToInt64()),'-TracePath',$sameDesktopSent,'-ReadyPath',$sameDesktopReady,'-DonePath',$sameDesktopDone,'-Count',[string]$sampleCount,'-IntervalMs',[string]$IntervalMs,'-BlockSize',[string]$SamplesPerTrial)
  $senderPid=[P5WindowInput]::StartOnNamedDesktop($pwsh,$senderArgs,(Split-Path $pwsh),$desktopName)
  $activeTrafficPid=[int]$senderPid
  $senderProc=[Diagnostics.Process]::GetProcessById([int]$senderPid)
  $null=Wait-File $sameDesktopReady 5000 $proc
  $measureWait=[Diagnostics.Stopwatch]::StartNew()
  $timeoutMs=$sampleCount*$IntervalMs+10000
  while($measureWait.ElapsedMilliseconds -lt $timeoutMs -and -not (Test-Path -LiteralPath $sameDesktopDone)) {
    $proc.Refresh(); if($proc.HasExited) { throw "$tag application exited during input measurement" }
    $senderProc.Refresh(); if($senderProc.HasExited) { break }
    $now=[Diagnostics.Stopwatch]::GetTimestamp()
    if($now -ge $nextMemorySample) {
      $peakPrivate=[Math]::Max($peakPrivate,$proc.PrivateMemorySize64)
      $peakWorking=[Math]::Max($peakWorking,$proc.WorkingSet64)
      if($trafficChild) { $trafficChild.Refresh(); $trafficPeakPrivate=[Math]::Max($trafficPeakPrivate,$trafficChild.PrivateMemorySize64); $trafficPeakWorking=[Math]::Max($trafficPeakWorking,$trafficChild.WorkingSet64) }
      $nextMemorySample=$now+[long]($frequency/10)
    }
    Start-Sleep -Milliseconds 10
  }
  if(-not (Test-Path -LiteralPath $sameDesktopDone)) { throw "$tag same-desktop WM_CHAR sender failed before completing $sampleCount samples" }
  $senderProc.Refresh()
  if(-not $senderProc.HasExited) { Stop-Process -Id $senderPid -Force -ErrorAction SilentlyContinue; $senderProc.WaitForExit(3000) | Out-Null }
  if(-not $senderProc.HasExited) { throw "$tag input sender cleanup failed (pid=$senderPid)" }
  $activeTrafficPid=0
  foreach($line in Get-Content -LiteralPath $sameDesktopSent) { $p=$line.Split(','); $sent.Add([pscustomobject]@{ordinal=[int]$p[0];byte=[byte]$p[1];send_ticks=[long]$p[2];block=[int]$p[3]}) }
  if($sent.Count -ne $sampleCount) { throw "$tag sender CSV has $($sent.Count) rows; expected $sampleCount" }
  $endTick=[Diagnostics.Stopwatch]::GetTimestamp()
  if($trafficPid -and -not (Get-ProcessOrNull $trafficPid)) { throw "$tag traffic child exited during measurement" }
  $trafficCyclesAtEnd=if($trafficStatus -and (Test-Path $trafficStatus)){[int](Get-Content $trafficStatus -Raw)}else{0}
  $trafficAttemptsAtEnd=if(Test-Path $trafficAttempts){[int](Get-Content $trafficAttempts -Raw)}else{0}
  if($case.Secondary -eq 'graphics' -and $trafficCyclesAtEnd -le $trafficCyclesAtStart) { throw "$tag completed no graphics cycle during foreground measurement" }
  if($case.Secondary -eq 'ack' -and (([int](Get-Content $trafficAttempts -Raw)) -lt 33 -or -not (Test-Path -LiteralPath $pressurePassed))) { throw "$tag did not retain its verified 33-command acknowledgement pressure through measurement" }
  $proc.Refresh()
  $endAppCpu=$proc.TotalProcessorTime.TotalMilliseconds
  $listener=Get-ProcessOrNull $listenerPid
  $endChildCpu=if($listener){$listener.TotalProcessorTime.TotalMilliseconds}else{$startChildCpu}
  $trafficChild=if($trafficPid){Get-ProcessOrNull $trafficPid}else{$null}
  $endTrafficChildCpu=if($trafficChild){$trafficChild.TotalProcessorTime.TotalMilliseconds}else{$startTrafficChildCpu}
  $peakPrivate=[Math]::Max($peakPrivate,$proc.PrivateMemorySize64)
  $peakWorking=[Math]::Max($peakWorking,$proc.WorkingSet64)
  if($trafficChild) { $trafficPeakPrivate=[Math]::Max($trafficPeakPrivate,$trafficChild.PrivateMemorySize64); $trafficPeakWorking=[Math]::Max($trafficPeakWorking,$trafficChild.WorkingSet64) }

  if($case.Graphics -or $case.Secondary) {
    [IO.File]::WriteAllText($stopTraffic,'stop',[Text.Encoding]::ASCII)
    if($case.Secondary -eq 'ack') {
      if([int](Get-Content -LiteralPath $trafficAttempts -Raw) -lt 33) { throw "$tag acknowledgement child sent fewer than 33 pressure queries" }
      $trafficStopWait=[Diagnostics.Stopwatch]::StartNew()
      while($trafficStopWait.ElapsedMilliseconds -lt 3000 -and (Get-ProcessOrNull $trafficPid)) { Start-Sleep -Milliseconds 25 }
      if(Get-ProcessOrNull $trafficPid) { throw "$tag acknowledgement child did not stop after the bounded stop request" }
    } elseif(-not (Test-Path -LiteralPath $trafficStatus) -or [int](Get-Content -LiteralPath $trafficStatus -Raw) -lt 1) { throw "$tag graphics writer did not complete a transaction cycle" }
    if($case.Secondary -eq 'graphics') {
      $cleanupWait=[Diagnostics.Stopwatch]::StartNew()
      while($cleanupWait.ElapsedMilliseconds -lt 5000 -and -not (Test-Path -LiteralPath $trafficCleanup)) { $proc.Refresh(); if($proc.HasExited){break}; Start-Sleep -Milliseconds 25 }
      if(-not (Test-Path -LiteralPath $trafficCleanup) -or (Get-Content -LiteralPath $trafficCleanup -Raw) -ne 'final-delete-sent') { throw "$tag traffic child did not send its final bounded cleanup delete" }
      $childStopWait=[Diagnostics.Stopwatch]::StartNew()
      while($childStopWait.ElapsedMilliseconds -lt 3000 -and (Get-ProcessOrNull $trafficPid)) { Start-Sleep -Milliseconds 25 }
      if(Get-ProcessOrNull $trafficPid) { throw "$tag graphics traffic child did not exit after cleanup" }
    }
  }
  $trafficCycles=if(Test-Path -LiteralPath $trafficStatus){[int](Get-Content -LiteralPath $trafficStatus -Raw)}else{0}
  if($case.Secondary -eq 'ack') {
    $releaseWait=[Diagnostics.Stopwatch]::StartNew()
    while($releaseWait.ElapsedMilliseconds -lt 10000 -and -not (Test-Path -LiteralPath $releasePassed)) { $proc.Refresh(); if($proc.HasExited){break}; Start-Sleep -Milliseconds 25 }
    if(-not (Test-Path -LiteralPath $releasePassed)) { throw "$tag did not release the tested acknowledgement pressure before shutdown" }
  }
  $proc.Refresh()
  if(-not $proc.HasExited) {
    # The scripted quit may already have destroyed the HWND while worker joins
    # finish. Treat a failed close post as a shutdown wait, not an immediate
    # failure; require the process itself to exit within the bounded deadline.
    $null=[P5WindowInput]::Close($window)
    $wait=[Diagnostics.Stopwatch]::StartNew()
    while($wait.ElapsedMilliseconds -lt 18000) {
      $proc.Refresh(); if($proc.HasExited) { break }
      Start-Sleep -Milliseconds 50
    }
    $proc.Refresh()
  }
  if(-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force; throw "$tag application window did not close cleanly" }
  $activeProc=$null; $activeWindow=[IntPtr]::Zero; $activeTrafficPid=0; $activeStopPath=$null
  $appExitCode=[P5WindowInput]::ExitCode([uint32]$proc.Id)
  [P5WindowInput]::CloseAppHandle([uint32]$proc.Id)
  if($appExitCode -ne 0) { throw "$tag exit=$appExitCode" }
  if(-not (Test-Path -LiteralPath $diag)) { throw "$tag diagnostic file was not written" }
  if($case.Secondary -eq 'ack' -and (-not (Test-Path -LiteralPath $pressurePassed) -or -not (Select-String -LiteralPath $pressurePassed -Pattern 'P5_TRAFFIC_READY' -Quiet))) { throw "$tag acknowledgement backpressure assertion did not complete after the traffic child became ready" }
  $diagnostics=Get-Content -LiteralPath $diag -Raw | ConvertFrom-Json
  if($case.Secondary -eq 'graphics' -and ($diagnostics.graphics.total_images -ne 0 -or $diagnostics.graphics.total_placements -ne 0 -or $diagnostics.graphics.total_pending -ne 0 -or $diagnostics.graphics.process_pending_bytes -ne 0 -or $diagnostics.graphics.process_gpu_bytes -ne 0)) { throw "$tag graphics resources were not settled after cleanup: $($diagnostics.graphics | ConvertTo-Json -Compress)" }
  if($case.Secondary -and ($diagnostics.session_count -ne 2 -or $diagnostics.new_session_count -lt 1)) { throw "$tag diagnostics do not prove two child sessions" }
  if($case.Secondary -and $diagnostics.total_session_out_bytes -le 46) { throw "$tag diagnostics show no secondary child output beyond startup markers" }
  [P5WindowInput]::CloseDesktopByName($desktopName); $activeDesktopName=$null

  $recv=@(Get-Content -LiteralPath $trace | ForEach-Object { $parts=$_.Split(','); [pscustomobject]@{ordinal=[int]$parts[0];byte=[byte]$parts[1];recv_ticks=[long]$parts[2]} })
  $errors=[Collections.Generic.List[string]]::new()
  if($recv.Count -ne $sent.Count) { $errors.Add("missing-or-duplicate:$($sent.Count-$recv.Count)") }
  $measured=[Collections.Generic.List[double]]::new()
  for($i=0;$i -lt [Math]::Min($sent.Count,$recv.Count);$i++) {
    if($recv[$i].ordinal -ne ($i+1) -or $recv[$i].byte -ne $sent[$i].byte) { $errors.Add("reordered-or-corrupt-at:$($i+1)"); break }
    $latency=($recv[$i].recv_ticks-$sent[$i].send_ticks)*1000.0/$frequency
    if($latency -lt 0) { $errors.Add("negative-latency-at:$($i+1)"); break }
    if($sent[$i].block -gt 0) { $measured.Add($latency) }
  }
  if($errors.Count) { throw "$tag integrity failure: $($errors -join ';')" }

  $appCpu=$endAppCpu-$startAppCpu
  $childCpu=$endChildCpu-$startChildCpu
  $trafficChildCpu=$endTrafficChildCpu-$startTrafficChildCpu
  $otherSessionCpu=$trafficChildCpu
  $elapsedMs=($endTick-$sent[0].send_ticks)*1000.0/$frequency
  $row=[pscustomobject]@{
    case=$tag; input_method=$InputMethod; trials=$MeasuredTrials; samples_per_trial=$SamplesPerTrial; samples=$measured.Count
    median_ms=[Math]::Round((Quantile $measured 0.50),3); p95_ms=[Math]::Round((Quantile $measured 0.95),3)
    p99_ms=[Math]::Round((Quantile $measured 0.99),3); max_ms=[Math]::Round((($measured|Measure-Object -Maximum).Maximum),3)
    input_integrity='ordered; no missing or duplicate measured characters'
    app_cpu_ms=[Math]::Round($appCpu,1); child_cpu_ms=[Math]::Round($childCpu,1); other_session_cpu_ms=[Math]::Round($otherSessionCpu,1)
    aggregate_cpu_percent_one_core=[Math]::Round(100*($appCpu+$childCpu+$otherSessionCpu)/$elapsedMs,2)
    app_private_peak_mib=[Math]::Round($peakPrivate/1MB,2); app_working_set_peak_mib=[Math]::Round($peakWorking/1MB,2)
    other_session_private_peak_mib=[Math]::Round($trafficPeakPrivate/1MB,2)
    other_session_working_set_peak_mib=[Math]::Round($trafficPeakWorking/1MB,2)
    graphics_cpu_peak_bytes=$diagnostics.graphics.process_cpu_peak; gpu_peak_bytes=$diagnostics.graphics.process_gpu_peak
    graphics_cpu_bytes_at_exit_diagnostics=$diagnostics.graphics.process_cpu_bytes
    graphics_gpu_bytes_at_exit_diagnostics=$diagnostics.graphics.process_gpu_bytes; images_at_exit_diagnostics=$diagnostics.graphics.total_images
    placements_at_exit_diagnostics=$diagnostics.graphics.total_placements; pending_bytes_at_exit_diagnostics=$diagnostics.graphics.process_pending_bytes
    pty_in_bytes=$diagnostics.pty_in_bytes; pty_in_high_water=$diagnostics.pty_in_high_water
    pty_in_backpressure_waits=$diagnostics.pty_in_backpressure_waits
    graphics_writer_cycles=$trafficCycles; graphics_cycles_during_measurement=($trafficCyclesAtEnd-$trafficCyclesAtStart)
    graphics_transactions_attempted_during_measurement=($trafficAttemptsAtEnd-$trafficAttemptsAtStart)
    graphics_cleanup_verified=($case.Secondary -eq 'graphics' -and $diagnostics.graphics.total_images -eq 0 -and $diagnostics.graphics.total_placements -eq 0 -and $diagnostics.graphics.total_pending -eq 0 -and $diagnostics.graphics.process_pending_bytes -eq 0 -and $diagnostics.graphics.process_gpu_bytes -eq 0)
    ack_pressure_asserted=($case.Secondary -eq 'ack' -and (Test-Path -LiteralPath $pressurePassed))
    ack_pressure_commands=if($case.Secondary -eq 'ack'){[int](Get-Content $trafficAttempts -Raw)}else{0}
    ack_pressure_verified_after_measurement=($case.Secondary -eq 'ack' -and (Test-Path -LiteralPath $pressureEnd))
    pty_out_bytes=$diagnostics.pty_out_bytes
    total_session_out_bytes=$diagnostics.total_session_out_bytes; total_session_in_bytes=$diagnostics.total_session_in_bytes
    elapsed_ms=[Math]::Round($elapsedMs,1)
  }
  $results.Add($row)
  $sent | Export-Csv -LiteralPath (Join-Path $root "$tag-sent.csv")
  $recv | Export-Csv -LiteralPath (Join-Path $root "$tag-received.csv")
  $proc.Dispose()
}

$results | Export-Csv -LiteralPath (Join-Path $root 'summary.csv')
$results | Format-Table case,samples,median_ms,p95_ms,p99_ms,max_ms,aggregate_cpu_percent_one_core,app_private_peak_mib,app_working_set_peak_mib,gpu_peak_bytes,graphics_cpu_bytes_at_exit_diagnostics,graphics_gpu_bytes_at_exit_diagnostics,images_at_exit_diagnostics,placements_at_exit_diagnostics -AutoSize
