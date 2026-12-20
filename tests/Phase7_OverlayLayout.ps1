param(
    [string]$Exe = 'cache/phase7-acceptance/graphics/ReleaseFast/bin/fano-gfx.exe',
    [string]$OutDir = 'cache/phase7-acceptance/overlay',
    [switch]$Capture,
    [switch]$Baseline,
    [switch]$RecordRaw
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$path = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$config = [IO.File]::ReadAllText((Join-Path (Get-Location) 'config/default.toml'))
$config = $config.Replace('enabled = false # OSC 133', 'enabled = true # OSC 133').Replace('command_text = false', 'command_text = true').Replace('confirm_close_busy = true', 'confirm_close_busy = false')
$configPath = Join-Path $root 'config.toml'
[IO.File]::WriteAllText($configPath, $config, [Text.UTF8Encoding]::new($false))
$hook = (Resolve-Path shell-integration/powershell/fano.ps1).Path.Replace("'", "''")
$history = (Join-Path $root 'psreadline-history.txt').Replace("'", "''")
$setup = "Import-Module PSReadLine`nSet-PSReadLineOption -HistorySavePath '$history' -HistorySaveStyle SaveNothing -PredictionSource None`n`$global:OverlayPromptCount=0`nfunction global:prompt { `$global:OverlayPromptCount++; 'OVERLAY_READY_' + `$global:OverlayPromptCount + '> ' }`n. '$hook'`nEnable-FanoShellIntegration -ReportCommandText`n"
$setupPath = Join-Path $root 'setup.ps1'
[IO.File]::WriteAllText($setupPath, $setup, [Text.UTF8Encoding]::new($false))
$steps = [Collections.Generic.List[string]]::new()
$names = [Collections.Generic.List[string]]::new()
function Save-Overlay([string]$name) {
    $names.Add($name)
    $steps.Add('wait_ms 60')
    if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $root "$name.bmp")) }
    $steps.Add('snapshot_modal ' + (Join-Path $root "$name.txt"))
}
$steps.Add('wait_text_strict OVERLAY_READY_1> 15000')
if ($RecordRaw) { $steps.Add('exec_action start_capture') }
$steps.Add("type Write-Output ('LAYOUT_'+'COMMAND')")
$steps.Add('enter')
$steps.Add('wait_text_strict LAYOUT_COMMAND 10000')
$steps.Add('wait_text_strict OVERLAY_READY_2> 10000')
$steps.Add("type Write-Output ('LAYOUT_'+'SECOND')")
$steps.Add('enter')
$steps.Add('wait_text_strict OVERLAY_READY_3> 10000')
$steps.Add('exec_action open_command_history')
Save-Overlay 'history-wide'
$steps.Add('send_hotkey 26 0')
$steps.Add('exec_action inspect_history_selection')
Save-Overlay 'inspection-wide'
if (-not $Baseline) {
    $steps.Add('send_hotkey 57 7')
    Save-Overlay 'directory-full'
    $steps.Add('send_hotkey 23 2')
    Save-Overlay 'directory-end'
    $steps.Add('modal_close')
    $steps.Add('exec_action open_command_history')
    $steps.Add('send_hotkey 26 0')
    $steps.Add('exec_action inspect_history_selection')
}
$steps.Add('exec_action toggle_history_output_preview')
Save-Overlay 'inspection-expanded'
$steps.Add('exec_action toggle_history_bookmarks')
Save-Overlay 'bookmarks'
$steps.Add('modal_close')
$steps.Add('exec_action open_command_history')
$steps.Add('type_ui LAYOUT_')
$steps.Add('send_hotkey 28 0')
$steps.Add('exec_action mark_history_compare_anchor')
$steps.Add('send_hotkey 26 0')
$steps.Add('exec_action compare_command_outputs')
Save-Overlay 'comparison'
$steps.Add('modal_close')
$steps.Add('exec_action open_command_history')
$steps.Add('resize 420 660')
Save-Overlay 'history-narrow'
for ($i = 0; $i -lt 7; $i++) { $steps.Add('exec_action font_increase') }
Save-Overlay 'history-zoom'
$steps.Add('resize 320 240')
Save-Overlay 'history-short'
$steps.Add('resize 1080 660')
$steps.Add('exec_action font_reset')
$steps.Add('send_hotkey 26 0')
$steps.Add('exec_action inspect_history_selection')
Save-Overlay 'inspection-resized'
$steps.Add('modal_close')
$steps.Add('exec_action open_action_palette')
Save-Overlay 'palette'
$steps.Add('modal_close')
$steps.Add('exec_action toggle_inspector')
Save-Overlay 'protocol'
$steps.Add('modal_close')
$steps.Add('exec_action toggle_metrics')
Save-Overlay 'metrics'
$steps.Add('modal_close')
$steps.Add('inspect_env')
Save-Overlay 'environment'
$steps.Add('modal_close')
$steps.Add('open_profile_chooser new_tab')
Save-Overlay 'profiles'
$steps.Add('modal_close')
$steps.Add('workspace_manager_at ' + (Join-Path $root 'synthetic-workspaces'))
Save-Overlay 'workspaces'
$steps.Add('modal_close')
if ($RecordRaw) {
    $steps.Add('exec_action stop_capture')
    $steps.Add('snapshot_capture ' + (Join-Path $root 'transport.fanocap'))
    $steps.Add('exec_action discard_capture')
}
$steps.Add('quit')
$scriptPath = Join-Path $root 'layout.script'
[IO.File]::WriteAllLines($scriptPath, $steps, [Text.UTF8Encoding]::new($false))
$pwsh = (Get-Command pwsh).Source
$shellArgs = '-NoLogo -NoProfile -NoExit -File "' + $setupPath + '"'
$argv = @('--test-hidden', '--config', $configPath, '--profile', 'pwsh', '--shell', $pwsh, '--shell-args', $shellArgs, '--test-script', $scriptPath)
$line = ($argv | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
$process = Start-Process -FilePath $path -ArgumentList $line -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
try {
    if (-not $process.WaitForExit(45000)) { throw 'Overlay fixture timeout' }
    if ($process.ExitCode -ne 0) { throw "Overlay fixture exit $($process.ExitCode)" }
    $results = foreach ($name in $names) {
        $text = [IO.File]::ReadAllText((Join-Path $root "$name.txt"))
        if (-not $text.Contains('OPEN=true')) { throw "$name did not open" }
        if (-not $Baseline) {
            $match = [regex]::Match($text, 'FOOTER_LINES=(\d+) CONDENSED=(true|false) VISIBLE_ROWS=(\d+) ROW_FIRST=(\d+) PANEL=(\d+),(\d+),(\d+),(\d+)')
            if (-not $match.Success -or [int]$match.Groups[1].Value -lt 1) { throw "$name missing footer geometry" }
            if ($name -eq 'history-wide' -and [int]$match.Groups[1].Value -lt 2) { throw 'History footer did not wrap' }
            if ($name -eq 'workspaces' -and -not $text.Contains('R rename, D duplicate, O file')) { throw 'Workspace guidance fell back to an incomplete short hint' }
            if ($name -eq 'inspection-expanded' -and (-not $text.Contains('LAYOUT_SECOND') -or $text.Contains('OVERLAY_READY_3>'))) { throw 'Output preview includes the next prompt or omits actual output' }
            if ($name -eq 'inspection-resized' -and -not $text.Contains('unavailable')) { throw 'Resize left active ConPTY command ranges available' }
            if ($name -eq 'directory-full') {
                $wrapped = ([regex]::Matches($text, '(?m)^ROW\[\d+\] SEL=(?:true|false) (.*) \[\d+\]\r?$') | ForEach-Object { $_.Groups[1].Value }) -join ''
                if ($wrapped -cne $root) { throw "Recorded directory was clipped or altered: $wrapped" }
            }
        }
        $capturePath = Join-Path $root "$name.bmp"
        if ($Capture -and -not (Test-Path -LiteralPath $capturePath)) { throw "$name missing GPU readback" }
        [pscustomobject]@{ Name = $name; Snapshot = "$name.txt"; GpuReadback = [bool]$Capture; BuildSha256 = (Get-FileHash $path).Hash; Baseline = [bool]$Baseline }
    }
    $results | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
} finally {
    $process.Refresh()
    if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
    $process.Dispose()
}
Write-Output "OVERLAY_LAYOUT PASS count=$($names.Count) capture=$Capture baseline=$Baseline"
