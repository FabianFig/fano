param(
    [string]$Exe = 'build/release-fast/bin/fano.exe',
    [string]$OutDir = 'cache/phase4b-screenshots'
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

public static class WinCap4B {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    public static void InitDpi() { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
}
'@
[WinCap4B]::InitDpi()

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
$backdrop.Text = 'SyntheticPhase4BBackdrop'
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

function Capture-Scenario([string]$Name, [string[]]$ExtraArgs, [string]$ScriptBody, [string]$PngFile) {
    $scriptFile = Join-Path $outRoot "${Name}_script.txt"
    $doneFlag = Join-Path $outRoot "${Name}_ready.txt"
    Remove-Item $doneFlag -Force -ErrorAction SilentlyContinue
    $fullScript = $ScriptBody + "`r`nsnapshot_interop $doneFlag`r`nwait_ms 3500`r`nquit`r`n"
    [IO.File]::WriteAllText($scriptFile, $fullScript, [Text.Encoding]::ASCII)

    $argList = Format-WinArgs (@('--test-script', $scriptFile, '--x', '160', '--y', '120', '--width', '1040', '--height', '660') + $ExtraArgs)
    $proc = Start-Process -FilePath $exePath -WorkingDirectory $binDir -ArgumentList $argList -PassThru
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path $doneFlag) -and $sw.ElapsedMilliseconds -lt 18000) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 60
        }
        if (-not (Test-Path $doneFlag)) { throw "Scenario $Name timed out waiting for ready marker" }
        Start-Sleep -Milliseconds 420
        $proc.Refresh()
        if ($proc.MainWindowHandle -eq 0) { throw "Scenario $Name lost main window handle" }
        [WinCap4B]::BringWindowToTop($proc.MainWindowHandle) | Out-Null
        [WinCap4B]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 220

        $r = New-Object WinCap4B+RECT
        [void][WinCap4B]::GetWindowRect($proc.MainWindowHandle, [ref]$r)
        $w = [Math]::Max(1, $r.Right - $r.Left)
        $h = [Math]::Max(1, $r.Bottom - $r.Top)
        $bmp = New-Object System.Drawing.Bitmap($w, $h)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object System.Drawing.Size($w, $h)))
        $gfx.Dispose()
        $outPath = Join-Path $outRoot $PngFile
        $bmp.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Host "Captured $outPath (${w}x${h})"
    } finally {
        if (-not $proc.WaitForExit(6000)) { Stop-ProcessTree $proc.Id }
    }
}

try {
    $cfgBase = Join-Path $outRoot 'cap_base.toml'
    [IO.File]::WriteAllText($cfgBase, @"
default_profile = "cmd"
theme = "high_contrast_dark"
[window]
backdrop = "acrylic"
background_opacity = 0.80
title_mode = "concise"
[search]
case_sensitive = false
regex = false
scope = "pane"
"@, [Text.Encoding]::ASCII)

    Capture-Scenario '01_search_single' @('--config', $cfgBase) @"
wait_text_strict > 5000
type set "CAP=SYNTH_"
enter
type echo %CAP%Match_One && echo %CAP%Match_Two && echo %CAP%Log_Clean
enter
wait_text_strict SYNTH_Log_Clean 4000
search_open
search_type SYNTH_Match
"@ '01_search_single.png'

    Capture-Scenario '02_search_split_tabs' @('--config', $cfgBase) @"
wait_text_strict > 5000
type set "CAP=SPLIT_"
enter
type echo %CAP%Pane_Left_Token
enter
wait_text_strict SPLIT_Pane_Left_Token 4000
split_v_profile cmd
wait_text_strict > 5000
type set "CAP=SPLIT_"
enter
type echo %CAP%Pane_Right_Token
enter
wait_text_strict SPLIT_Pane_Right_Token 4000
new_tab_profile cmd
wait_text_strict > 5000
exec_action prev_tab
wait_ms 150
search_open
exec_action toggle_search_scope
search_type SPLIT_Pane
"@ '02_search_split_tabs.png'

    Capture-Scenario '03_profile_chooser' @('--config', $cfgBase) @"
wait_text_strict > 5000
open_profile_chooser equivalent_dir
"@ '03_profile_chooser.png'

    Capture-Scenario '04_env_inspector' @('--config', $cfgBase) @"
wait_text_strict > 5000
inspect_env
"@ '04_env_inspector.png'

    Capture-Scenario '05_focus_clean' @('--config', $cfgBase, '--focus-mode', '--decorations', 'none') @"
wait_text_strict > 5000
type echo Focus Mode Minimal Chrome Clean
enter
"@ '05_focus_clean.png'
} finally {
    $backdrop.Close()
    $backdrop.Dispose()
}
Write-Host "Phase 4B screenshots saved under $outRoot"
