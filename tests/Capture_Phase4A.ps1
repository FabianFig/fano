param(
    [string]$Exe = 'build/release-fast/bin/fano.exe',
    [string]$OutDir = 'cache/phase4a-screenshots'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repoRoot

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
New-Item -ItemType Directory -Force $OutDir | Out-Null
$outRoot = (Resolve-Path $OutDir).Path

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;

public static class WinCap4A {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    public static void InitDpi() { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
}
'@
[WinCap4A]::InitDpi()

function Stop-ProcessTree([int]$RootPid) {
    try { & taskkill.exe /PID $RootPid /T /F 2>$null | Out-Null } catch {}
    try { Stop-Process -Id $RootPid -Force -ErrorAction SilentlyContinue } catch {}
}

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_.Replace('"', '\"')) + '"' }
        elseif ($_ -eq '') { '""' }
        else { $_ }
    }) -join ' '
}

$backdrop = New-Object System.Windows.Forms.Form
$backdrop.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$backdrop.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$backdrop.Location = New-Object System.Drawing.Point(80, 60)
$backdrop.Size = New-Object System.Drawing.Size(1240, 820)
$backdrop.ShowInTaskbar = $false
$backdrop.Text = 'SyntheticPhase4ABackdrop'
$backdrop.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $w = $sender.Width
    $h = $sender.Height
    $b1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 22, 74, 126))
    $b2 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 114, 48, 92))
    $g.FillRectangle($b1, 0, 0, [int]($w / 2), $h)
    $g.FillRectangle($b2, [int]($w / 2), 0, $w - [int]($w / 2), $h)
    $b1.Dispose(); $b2.Dispose()

    $st = $g.Save()
    $g.TranslateTransform([float]($w / 2.0), [float]($h / 2.0))
    $g.RotateTransform(-30.0)
    $s1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(190, 56, 188, 210))
    $s2 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(190, 232, 148, 70))
    $span = $w + $h
    $idx = 0
    for ($sx = -$span; $sx -lt $span; $sx += 200) {
        $br = if (($idx % 2) -eq 0) { $s1 } else { $s2 }
        $g.FillRectangle($br, $sx, -$span, 84, $span * 2)
        $idx++
    }
    $s1.Dispose(); $s2.Dispose()
    $g.Restore($st)
})
$backdrop.Show()
[System.Windows.Forms.Application]::DoEvents()

function Capture-Rect([int]$x, [int]$y, [int]$w, [int]$h, [string]$dest) {
    if ($w -le 0 -or $h -le 0) { throw "Invalid capture rect ${w}x${h} for $dest" }
    $bmp = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size($w, $h)))
    $g.Dispose()
    $bmp.Save($dest, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
}

function Wait-Flag([string]$Path, [int]$TimeoutMs, [System.Diagnostics.Process]$Proc, [string]$Label) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path $Path) -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if ($Proc.HasExited) { throw "[$Label] terminal exited before flag (exit=$($Proc.ExitCode))" }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 40
    }
    if (-not (Test-Path $Path)) { throw "[$Label] timed out waiting for flag after ${TimeoutMs}ms" }
}

function Capture-TerminalWindow([System.Diagnostics.Process]$Proc, [string]$Dest, [int]$Pad = 18, [bool]$ClampBackdrop = $true) {
    $Proc.Refresh()
    $hwnd = $Proc.MainWindowHandle
    if ($hwnd -eq [IntPtr]::Zero) { throw "No main window handle for $Dest" }
    [WinCap4A]::SetForegroundWindow($hwnd) | Out-Null
    [WinCap4A]::BringWindowToTop($hwnd) | Out-Null
    Start-Sleep -Milliseconds 220
    $r = New-Object WinCap4A+RECT
    if (-not [WinCap4A]::GetWindowRect($hwnd, [ref]$r)) { throw "GetWindowRect failed for $Dest" }
    $x = $r.Left - $Pad
    $y = $r.Top - $Pad
    $w = ($r.Right - $r.Left) + 2 * $Pad
    $h = ($r.Bottom - $r.Top) + 2 * $Pad
    if ($ClampBackdrop) {
        $bx0 = 80; $by0 = 60; $bx1 = 1320; $by1 = 880
        $x0 = [Math]::Max($x, $bx0); $y0 = [Math]::Max($y, $by0)
        $x1 = [Math]::Min($x + $w, $bx1); $y1 = [Math]::Min($y + $h, $by1)
        $x = $x0; $y = $y0; $w = $x1 - $x0; $h = $y1 - $y0
    }
    Capture-Rect $x $y $w $h $Dest
    return "${w}x${h}"
}

function Run-CaptureProcess([string]$Label, [string]$ScriptBody, [string[]]$ExtraArgs, [string[]]$FlagNames) {
    $flagPaths = @{}
    foreach ($fn in $FlagNames) {
        $fp = Join-Path $outRoot ("flag_" + $fn + ".txt")
        if (Test-Path $fp) { Remove-Item $fp -Force }
        $flagPaths[$fn] = $fp
    }
    $body = $ScriptBody
    foreach ($fn in $FlagNames) {
        $body = $body.Replace("__FLAG_$fn" + "__", $flagPaths[$fn])
    }
    $sc = Join-Path $outRoot ("cap_" + $Label + ".script")
    $body | Set-Content $sc -Encoding UTF8
    $allArgs = @('--no-config', '--profile', 'cmd', '--test-script', $sc) + $ExtraArgs
    $argStr = Format-WinArgs $allArgs
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru
    return [PSCustomObject]@{ Proc = $proc; Flags = $flagPaths; Dir = $outRoot }
}

try {
    $synDir = Join-Path $outRoot 'syn_work'
    New-Item -ItemType Directory -Force $synDir | Out-Null
    $esc = [char]27
    $shellArgs = "/d /k prompt `$G "

    # Run 1: single tab, tabs + nested splits, maximized pane, focus mode (minimal decorations, synthetic backdrop)
    $scriptMain = @"
wait_ms 500
type cls & echo Primary Shell Pane & echo ANSI: ${esc}[36mcyan${esc}[0m ${esc}[32mgreen${esc}[0m ${esc}[33myellow${esc}[0m
enter
wait_text_strict Primary Shell Pane 5000
rename_tab Workspace
wait_ms 120
snapshot __FLAG_single__
wait_ms 900
exec_action split_vertical
wait_ms 450
type cls & echo Right Top Pane (Monitor)
enter
wait_text_strict Right Top Pane 5000
exec_action split_horizontal
wait_ms 450
type cls & echo Right Bottom Pane (Logs)
enter
wait_text_strict Right Bottom Pane 5000
exec_action new_tab
wait_ms 450
rename_tab Background
type cls & echo Background Build Tab
enter
wait_text_strict Background Build Tab 5000
exec_action select_tab_1
wait_ms 350
snapshot __FLAG_splits__
wait_ms 900
exec_action focus_pane_left
exec_action toggle_pane_maximize
wait_ms 350
snapshot __FLAG_max__
wait_ms 900
exec_action toggle_pane_maximize
exec_action toggle_focus_mode
wait_ms 350
snapshot __FLAG_focus__
wait_ms 900
quit
"@
    $runMainArgs = @('--shell-args', $shellArgs, '--cwd', $synDir, '--x', '160', '--y', '120', '--width', '1060', '--height', '680', '--tab-visibility', 'auto')
    $r1 = Run-CaptureProcess 'main' $scriptMain $runMainArgs @('single', 'splits', 'max', 'focus')
    try {
        Wait-Flag $r1.Flags['single'] 18000 $r1.Proc 'single'
        $d = Capture-TerminalWindow $r1.Proc (Join-Path $outRoot '04_single_tab_hidden_strip.png') 18 $true
        Write-Output "Captured 04_single_tab_hidden_strip.png ($d)"
        Wait-Flag $r1.Flags['splits'] 18000 $r1.Proc 'splits'
        $d = Capture-TerminalWindow $r1.Proc (Join-Path $outRoot '01_tabs_and_splits.png') 18 $true
        Write-Output "Captured 01_tabs_and_splits.png ($d)"
        Wait-Flag $r1.Flags['max'] 18000 $r1.Proc 'max'
        $d = Capture-TerminalWindow $r1.Proc (Join-Path $outRoot '02_pane_maximized.png') 18 $true
        Write-Output "Captured 02_pane_maximized.png ($d)"
        Wait-Flag $r1.Flags['focus'] 18000 $r1.Proc 'focus'
        $d = Capture-TerminalWindow $r1.Proc (Join-Path $outRoot '03_focus_mode.png') 18 $true
        Write-Output "Captured 03_focus_mode.png ($d)"
        if (-not $r1.Proc.WaitForExit(15000)) { throw 'main capture process exit timeout' }
    } finally {
        if (-not $r1.Proc.HasExited) { Stop-ProcessTree $r1.Proc.Id }
    }

    # Run 2: borderless (decorations=none) with top tab strip
    $scriptDecor = @"
wait_ms 500
type cls & echo Borderless Decorations None & echo Tab strip falls back to top placement
enter
wait_text_strict Borderless Decorations None 5000
exec_action new_tab
wait_ms 450
rename_tab Second
type cls & echo Second Tab In Borderless Window
enter
wait_text_strict Second Tab In Borderless Window 5000
exec_action select_tab_1
wait_ms 300
snapshot __FLAG_decor__
wait_ms 900
quit
"@
    $runDecorArgs = @('--shell-args', $shellArgs, '--cwd', $synDir, '--x', '160', '--y', '120', '--width', '1060', '--height', '680', '--decorations', 'none', '--tab-visibility', 'always', '--tab-placement', 'titlebar')
    $r2 = Run-CaptureProcess 'decor' $scriptDecor $runDecorArgs @('decor')
    try {
        Wait-Flag $r2.Flags['decor'] 20000 $r2.Proc 'decor'
        $d = Capture-TerminalWindow $r2.Proc (Join-Path $outRoot '05_decorations_none.png') 18 $true
        Write-Output "Captured 05_decorations_none.png ($d)"
        if (-not $r2.Proc.WaitForExit(15000)) { throw 'decor capture process exit timeout' }
    } finally {
        if (-not $r2.Proc.HasExited) { Stop-ProcessTree $r2.Proc.Id }
    }

    # Run 3: fullscreen (opaque to avoid exposing any private desktop content)
    $scriptFull = @"
wait_ms 500
type cls & echo Fullscreen Focus Surface & echo Synthetic opaque capture without desktop content
enter
wait_text_strict Fullscreen Focus Surface 5000
exec_action new_tab
wait_ms 450
rename_tab FullscreenTab
type cls & echo Fullscreen Multi-Tab Strip
enter
wait_text_strict Fullscreen Multi-Tab Strip 5000
exec_action select_tab_1
wait_ms 300
snapshot __FLAG_full__
wait_ms 900
quit
"@
    $runFullArgs = @('--shell-args', $shellArgs, '--cwd', $synDir, '--x', '160', '--y', '120', '--width', '1060', '--height', '680', '--backdrop', 'opaque', '--fullscreen', '--tab-visibility', 'auto')
    $r3 = Run-CaptureProcess 'full' $scriptFull $runFullArgs @('full')
    try {
        Wait-Flag $r3.Flags['full'] 20000 $r3.Proc 'full'
        $d = Capture-TerminalWindow $r3.Proc (Join-Path $outRoot '06_fullscreen.png') 0 $false
        Write-Output "Captured 06_fullscreen.png ($d)"
        if (-not $r3.Proc.WaitForExit(15000)) { throw 'fullscreen capture process exit timeout' }
    } finally {
        if (-not $r3.Proc.HasExited) { Stop-ProcessTree $r3.Proc.Id }
    }

    Write-Output "Captured sanitized Phase 4A screenshots under $OutDir"
} finally {
    $backdrop.Close()
    $backdrop.Dispose()
}
