param(
    [string]$Exe = 'build/debug/bin/fano.exe',
    [string]$OutDir = 'cache/phase6-audit-closure'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repo
$exePath = (Resolve-Path $Exe).Path
$root = Join-Path ([IO.Path]::GetFullPath($OutDir)) ([guid]::NewGuid().ToString('N'))
$data = Join-Path $root 'appdata'
$target = Join-Path $root 'redirect-target'
New-Item -ItemType Directory -Force $data, $target | Out-Null
$config = Join-Path $root 'config.toml'
$sourceConfig = [IO.File]::ReadAllText((Join-Path $repo 'config/default.toml'))
$sourceConfig = $sourceConfig.Replace('confirm_close_busy = true', 'confirm_close_busy = false')
[IO.File]::WriteAllText($config, $sourceConfig, [Text.UTF8Encoding]::new($false))
$script = Join-Path $root 'close.script'
[IO.File]::WriteAllText($script, "wait_ms 700`nquit`n")
$workspace = Join-Path $root 'fixture.toml'
$fixture = @'
[workspace]
version=1
name="Audit"
[[windows]]
width=800
height=600
maximized=false
[[tabs]]
window=0
root=0
focused_pane=0
[[panes]]
tab=0
profile="cmd"
[[nodes]]
tab=0
kind="leaf"
pane=0
[selection]
window=0
tab=0
'@
[IO.File]::WriteAllText($workspace, $fixture, [Text.UTF8Encoding]::new($false))
$originalHash = (Get-FileHash -LiteralPath $workspace).Hash
function Start-AuditProcess([string[]]$ArgList, [string]$Label) {
    $line = ($ArgList | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
    Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory $repo -WindowStyle Hidden -PassThru `
        -Environment @{ APPDATA = $data; LOCALAPPDATA = (Join-Path $root 'local') } `
        -RedirectStandardOutput (Join-Path $root "$Label.stdout") -RedirectStandardError (Join-Path $root "$Label.stderr")
}
function Wait-AuditExit($Process, [int]$ExpectedCode = 0) {
    if (-not $Process.WaitForExit(15000)) {
        & taskkill.exe /PID $Process.Id /T /F | Out-Null
        throw "Audit child $($Process.Id) timed out"
    }
    if (($ExpectedCode -eq 0 -and $Process.ExitCode -ne 0) -or ($ExpectedCode -ne 0 -and $Process.ExitCode -eq 0)) {
        throw "Unexpected exit code $($Process.ExitCode) for $($Process.Id)"
    }
}

# A junction needs no symlink privilege. Both sides are private synthetic data.
$managedParent = Join-Path $data 'fano'
New-Item -ItemType Directory -Force $managedParent | Out-Null
$junction = Join-Path $managedParent 'workspaces'
New-Item -ItemType Junction -Path $junction -Target $target | Out-Null
$p = Start-AuditProcess @('--no-config', '--list-workspaces') 'managed-reparse'
Wait-AuditExit $p
if (-not ([IO.File]::ReadAllText((Join-Path $root 'managed-reparse.stdout')) + [IO.File]::ReadAllText((Join-Path $root 'managed-reparse.stderr'))).Contains('Workspace storage could not be opened')) { throw 'Managed reparse was not rejected' }
if ((Get-ChildItem -LiteralPath $target -Force).Count -ne 0) { throw 'Managed reparse rejection modified the target' }
# Remove only the verified junction itself; never recurse into its target.
$junctionItem = Get-Item -LiteralPath $junction -Force
if ($junctionItem.LinkType -ne 'Junction' -or -not $junctionItem.FullName.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected junction cleanup target' }
Remove-Item -LiteralPath $junction -Force
Write-Output 'PHASE6_MANAGED_REPARSE PASS'

$stages = @('none', 'before_window', 'after_window', 'job_create', 'job_configure', 'process_create', 'job_assign', 'process_resume', 'reader_worker', 'writer_worker', 'waiter_worker')
$index = 0
foreach ($stage in $stages) {
    $name = "Local\Fano.WorkspaceStartup.$PID.$([DateTime]::UtcNow.Ticks).$index"
    $ready = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, "$name.ready")
    $partial = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, "$name.partial")
    try {
        $argsForChild = @('--config', $config, '--workspace', $workspace, '--test-hidden', '--test-script', $script, '--workspace-startup', $name)
        if ($stage -ne 'none') { $argsForChild += @('--test-startup-failure', $stage) }
        $p = Start-AuditProcess $argsForChild "failure-$stage"
        Wait-AuditExit $p $(if ($stage -in @('before_window', 'after_window')) { 1 } else { 0 })
        $gotReady = $ready.WaitOne(0)
        $gotPartial = $partial.WaitOne(0)
        if ($stage -eq 'none') {
            if (-not $gotReady -or $gotPartial) { throw 'Successful local startup was not reported precisely' }
        } elseif ($stage -in @('before_window', 'after_window')) {
            if ($gotReady -or $gotPartial) { throw 'Native initialization failure was reported as started' }
        } else {
            if ($gotReady -or -not $gotPartial) { throw "Failed shell startup was not reported as partial: $stage" }
        }
        $residual = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)")
        if ($residual.Count) { throw "Residual child after $stage : $($residual.ProcessId -join ',')" }
        if ((Get-FileHash -LiteralPath $workspace).Hash -ne $originalHash) { throw "Restoration failure changed workspace bytes: $stage" }
        Write-Output "PHASE6_STARTUP_FAILURE $stage PASS ready=$gotReady partial=$gotPartial"
    } finally {
        $ready.Dispose()
        $partial.Dispose()
    }
    $index++
}
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class FanoAuditWindows {
    delegate bool EnumProc(IntPtr hwnd, IntPtr param);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc proc, IntPtr param);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassNameW(IntPtr hwnd, StringBuilder name, int size);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr hwnd, uint msg, UIntPtr wp, IntPtr lp);
    public static IntPtr Find(uint pid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((hwnd, param) => { uint owner; GetWindowThreadProcessId(hwnd, out owner); var name = new StringBuilder(128); GetClassNameW(hwnd, name, name.Capacity); if (owner == pid && name.ToString() == "FanoAppWindowClass") { found = hwnd; return false; } return true; }, IntPtr.Zero);
        return found;
    }
    public static void Type(IntPtr hwnd, string value) {
        foreach (char ch in value) {
            if (ch == '\r') {
                if (!PostMessageW(hwnd, 0x100, (UIntPtr)13, (IntPtr)0x1c0001)) throw new Exception("Enter failed");
                PostMessageW(hwnd, 0x101, (UIntPtr)13, (IntPtr)0x1c0001);
            } else if (!PostMessageW(hwnd, 0x102, (UIntPtr)ch, (IntPtr)1)) throw new Exception("PostMessage failed");
        }
    }
}
'@
$multi = Join-Path $root 'multi.toml'
Copy-Item -LiteralPath (Join-Path $repo 'examples/workspaces/phase6-four-window.toml') -Destination $multi
$multiHash = (Get-FileHash -LiteralPath $multi).Hash
# A separate successful Fano window must survive failures in another restore.
$sentinel = Start-AuditProcess @('--config', $config, '--workspace', $workspace, '--test-hidden') 'unrelated'
$owned = [Collections.Generic.List[Diagnostics.Process]]::new()
$owned.Add($sentinel)
try {
    foreach ($stage in @('after_window', 'job_assign')) {
        $statusPath = Join-Path $root "multi-$stage-status.txt"
        $multiScript = Join-Path $root "multi-$stage.script"
        [IO.File]::WriteAllText($multiScript, "wait_ms 2000`nsnapshot_modal $statusPath`nwait_ms 10000`nquit`n")
        $parent = Start-AuditProcess @('--config', $config, '--workspace', $multi, '--test-hidden', '--test-script', $multiScript, '--test-startup-failure', $stage, '--test-failure-window', '1') "multi-$stage"
        $owned.Add($parent)
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while (-not (Test-Path -LiteralPath $statusPath) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
        if (-not (Test-Path -LiteralPath $statusPath)) { throw 'Missing multi-window startup report' }
        $statusText = [IO.File]::ReadAllText($statusPath)
        if (-not $statusText.Contains('2 started, 1 partial/failed, 0 unknown, 0 pending')) { throw "Incorrect partial restore report: $statusText" }
        $siblings = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($parent.Id)" | Where-Object { $_.ExecutablePath -eq $exePath })
        foreach ($sibling in $siblings) { $owned.Add((Get-Process -Id $sibling.ProcessId)) }
        $successful = @($siblings | Where-Object { $_.CommandLine -match '--workspace-window [23]' })
        if ($successful.Count -ne 2) { throw 'Successful siblings did not survive the failed sibling' }
        foreach ($sibling in $successful) {
            $receipt = Join-Path $root "receipt-$stage-$($sibling.ProcessId).txt"
            $hwnd = [FanoAuditWindows]::Find([uint32]$sibling.ProcessId)
            if ($hwnd -eq [IntPtr]::Zero) { throw 'Restored window has no HWND' }
            [FanoAuditWindows]::Type($hwnd, "echo independently-usable>`"$receipt`"`r")
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while (-not (Test-Path -LiteralPath $receipt) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
            if (-not (Test-Path -LiteralPath $receipt)) { throw 'Successful sibling did not process independent input' }
            if (-not [IO.File]::ReadAllText($receipt).Contains('independently-usable')) { throw 'Unexpected input receipt' }
        }
        foreach ($sibling in $siblings) {
            $siblingProcess = Get-Process -Id $sibling.ProcessId
            $null = $siblingProcess.Handle
            $hwnd = [FanoAuditWindows]::Find([uint32]$sibling.ProcessId)
            if ($hwnd -ne [IntPtr]::Zero) { [FanoAuditWindows]::PostMessageW($hwnd, 0x10, [UIntPtr]::Zero, [IntPtr]::Zero) | Out-Null }
            Wait-AuditExit $siblingProcess
        }
        if ($sentinel.HasExited -or $parent.HasExited) { throw 'Sibling closure affected an unrelated window' }
        [FanoAuditWindows]::PostMessageW([FanoAuditWindows]::Find([uint32]$parent.Id), 0x10, [UIntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        Wait-AuditExit $parent
        if ((Get-FileHash -LiteralPath $multi).Hash -ne $multiHash) { throw 'Partial restoration modified workspace bytes' }
        Write-Output "PHASE6_PARTIAL_RESTORE $stage PASS independent-input graceful-close unrelated-window-preserved"
    }
} finally {
    foreach ($left in Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -eq $exePath }) {
        if ($left.CommandLine -and $left.CommandLine.Contains($root)) {
            $owned.Add((Get-Process -Id $left.ProcessId))
        }
    }
    foreach ($process in $owned) {
        if (-not $process.HasExited) {
            $hwnd = [FanoAuditWindows]::Find([uint32]$process.Id)
            if ($hwnd -ne [IntPtr]::Zero) { [FanoAuditWindows]::PostMessageW($hwnd, 0x10, [UIntPtr]::Zero, [IntPtr]::Zero) | Out-Null }
            if (-not $process.WaitForExit(15000)) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
        }
    }
}
Write-Output "PHASE6_AUDIT_CLOSURE PASS evidence=$root"
