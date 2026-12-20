param(
    [string]$Exe = 'cache/phase7-paste/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-paste/view',
    [switch]$Capture
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$encoding = [Text.UTF8Encoding]::new($false)
$config = [IO.File]::ReadAllText('config/default.toml').Replace('paste_mode = "auto"', 'paste_mode = "review"').Replace('confirm_unsafe_paste = true', 'confirm_unsafe_paste = false').Replace('confirm_close_busy = true', 'confirm_close_busy = false')
$configPath = Join-Path $root 'config.toml'
[IO.File]::WriteAllText($configPath, $config, $encoding)
$setup = "Import-Module PSReadLine`nSet-PSReadLineOption -HistorySaveStyle SaveNothing -HistorySavePath './isolated-history.txt' -PredictionSource None`nfunction global:prompt { 'FANO_VIEW_READY> ' }`n"
$setupPath = Join-Path $root 'setup.ps1'
[IO.File]::WriteAllText($setupPath, $setup, $encoding)
$prefix = "[IO.File]::WriteAllText('unexpected-execution.txt','BAD')`n#"
$max = $prefix + ('x' * (65536 - $encoding.GetByteCount($prefix)))
$maxPath = Join-Path $root 'maximum.txt'
$largePath = Join-Path $root 'too-large.txt'
$hostilePath = Join-Path $root 'controls.txt'
[IO.File]::WriteAllText($maxPath, $max, $encoding)
[IO.File]::WriteAllText($largePath, $max + 'x', $encoding)
[IO.File]::WriteAllText($hostilePath, $prefix + "TAB`tCONTROL$([char]3)ESC$([char]27)[201~C1$([char]0x9b) café λ", $encoding)
$steps = [Collections.Generic.List[string]]::new()
$names = [Collections.Generic.List[string]]::new()
function View([string]$name) {
    $steps.Add('wait_ms 80')
    if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $root "$name.bmp")) }
    $steps.Add('snapshot_modal ' + (Join-Path $root "$name.txt"))
    $names.Add($name)
}
$steps.Add('wait_text_strict FANO_VIEW_READY> 15000')
$steps.Add('paste_file ' + $maxPath)
View 'maximum-end'
$steps.Add('send_hotkey 24 2')
View 'maximum-start'
$steps.Add('send_hotkey 23 2')
$steps.Add('send_hotkey 21 0')
View 'maximum-page'
for ($i = 0; $i -lt 4; $i++) { $steps.Add('exec_action font_increase') }
View 'zoom'
$steps.Add('resize 320 240')
View 'short'
$steps.Add('send_hotkey D 0')
$steps.Add('assert_no_file ' + (Join-Path $root 'unexpected-execution.txt'))
View 'short-submit-blocked'
$steps.Add('resize 1080 660')
$steps.Add('exec_action font_reset')
$steps.Add('send_hotkey 1B 0')
$steps.Add('paste_file ' + $largePath)
View 'too-large-rejected'
$steps.Add('assert_no_file ' + (Join-Path $root 'unexpected-execution.txt'))
$steps.Add('paste_file ' + $hostilePath)
$steps.Add('send_hotkey 24 2')
View 'controls-sanitized'
$steps.Add('send_hotkey 1B 0')
$steps.Add('assert_no_file ' + (Join-Path $root 'unexpected-execution.txt'))
$steps.Add('quit')
$script = Join-Path $root 'input.script'
[IO.File]::WriteAllLines($script, $steps, $encoding)
$argv = @('--test-hidden', '--config', $configPath, '--profile', 'pwsh', '--shell', (Get-Command pwsh).Source, '--shell-args', ('-NoLogo -NoProfile -NoExit -File "' + $setupPath + '"'), '--test-script', $script)
$line = ($argv | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
$process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $root 'stderr.txt')
try {
    if (-not $process.WaitForExit(45000)) { throw 'Review viewport fixture timeout' }
    if ($process.ExitCode -ne 0) { throw "Review viewport fixture exit $($process.ExitCode)" }
    foreach ($name in $names) {
        $text = [IO.File]::ReadAllText((Join-Path $root "$name.txt"))
        if ($name -eq 'too-large-rejected') {
            if (-not $text.Contains('OPEN=false') -or -not $text.Contains('64 KiB')) { throw 'Oversized paste was admitted or failed silently' }
        } else {
            if (-not $text.Contains('OPEN=true KIND=paste_review')) { throw "Review closed unexpectedly: $name" }
        }
        if ($Capture -and -not (Test-Path (Join-Path $root "$name.bmp"))) { throw "No GPU readback: $name" }
    }
    $end = [IO.File]::ReadAllText((Join-Path $root 'maximum-end.txt'))
    if (-not $end.Contains('65536/65536') -or -not $end.Contains('[65024..65536]')) { throw 'Maximum review did not expose bounded source window' }
    $short = [IO.File]::ReadAllText((Join-Path $root 'short-submit-blocked.txt'))
    if (-not $short.Contains('nothing inserted')) { throw 'Small viewport did not explicitly block submission' }
    $controls = [IO.File]::ReadAllText((Join-Path $root 'controls-sanitized.txt'))
    if ($controls.Contains([string][char]27) -or $controls.Contains([string][char]3) -or $controls.Contains([string][char]0x9b)) { throw 'Control payload entered retained display text' }
    [pscustomobject]@{ Passed = $true; MaximumBytes = 65536; RejectedBytes = 65537; States = $names.Count; BoundedSourceWindow = 2048; SmallViewportSubmissionBlocked = $true; NoCommandsExecuted = $true; BuildSha256 = (Get-FileHash $exePath).Hash } | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
    Write-Output "PASTE_VIEW PASS states=$($names.Count) maximum=65536 no execution"
} finally {
    $process.Refresh()
    if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
    $process.Dispose()
}
