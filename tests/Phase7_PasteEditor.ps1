param(
    [string]$Exe = 'cache/phase7-paste/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-paste/editor',
    [switch]$Capture
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$encoding = [Text.UTF8Encoding]::new($false)
$results = @()
foreach ($mode in @('on', 'off')) {
    $run = Join-Path $root $mode
    New-Item -ItemType Directory -Force $run | Out-Null
    $config = [IO.File]::ReadAllText('config/default.toml').Replace('paste_mode = "auto"', 'paste_mode = "review"').Replace('confirm_unsafe_paste = true', 'confirm_unsafe_paste = false').Replace('confirm_close_busy = true', 'confirm_close_busy = false')
    $configPath = Join-Path $run 'config.toml'
    [IO.File]::WriteAllText($configPath, $config, $encoding)
    $target = Join-Path $run 'editor-target.txt'
    [IO.File]::WriteAllText($target, '', $encoding)
    $payload = Join-Path $run 'paste.txt'
    [IO.File]::WriteAllText($payload, "alpha café λ`nbeta", $encoding)
    $linuxTarget = (& wsl.exe -e wslpath -a $target).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'wslpath failed' }
    $shellArgs = '-e vim -u NONE -U NONE -i NONE --noplugin -n -N -X -T xterm-256color '
    if ($mode -eq 'off') { $shellArgs += '-c "set t_BE= t_BD= t_PS= t_PE=" ' }
    $shellArgs += '"' + $linuxTarget + '"'
    $steps = [Collections.Generic.List[string]]::new()
    $steps.Add('wait_ms 600')
    $steps.Add('snapshot ' + (Join-Path $run 'startup.txt'))
    $steps.Add('type i')
    $steps.Add('wait_ms 100')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'before.txt'))
    $steps.Add('paste_file ' + $payload)
    $steps.Add('wait_ms 100')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'pasted.txt'))
    if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'pasted.bmp')) }
    if ($mode -eq 'off') { $steps.Add('send_hotkey D 0') }
    $steps.Add('send_hotkey 1B 0')
    $steps.Add('type :wq')
    $steps.Add('enter')
    $steps.Add('wait_ms 200')
    $steps.Add('quit')
    $script = Join-Path $run 'input.script'
    [IO.File]::WriteAllLines($script, $steps, $encoding)
    $argv = @('--test-hidden', '--config', $configPath, '--profile', 'wsl-bash', '--shell', (Get-Command wsl.exe).Source, '--shell-args', $shellArgs, '--test-script', $script)
    $line = ($argv | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
    $process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory $run -WindowStyle Hidden -PassThru
    try {
        if (-not $process.WaitForExit(20000)) { throw 'Editor fixture timeout' }
        if ($process.ExitCode -ne 0) { throw "Editor fixture exit $($process.ExitCode)" }
        $state = [IO.File]::ReadAllText((Join-Path $run 'pasted.txt'))
        if (-not $state.Contains('ALT=true')) { throw 'Vim did not enter the alternate screen' }
        if ($state.Contains('BRACKETED=true') -ne ($mode -eq 'on')) { throw 'Vim bracketed-paste mode did not match requested test mode' }
        if ($state.Contains('OPEN=true KIND=paste_review') -ne ($mode -eq 'off')) { throw 'Editor review route mismatch' }
        $actual = [IO.File]::ReadAllText($target).Replace("`r`n", "`n")
        if ($actual -cne "alpha café λ`nbeta`n") { throw "Editor text changed or an extra Enter was added: $actual" }
        $results += [pscustomobject]@{ Application = 'Installed WSL Vim 9.1'; Bracketed = $mode; AlternateScreen = $true; ExactEditedFile = $true; NoExtraEnter = $true; Passed = $true; BuildSha256 = (Get-FileHash $exePath).Hash }
        $results | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
        Write-Output "PASTE_EDITOR $mode PASS exact Unicode file, no extra Enter"
    } finally {
        $process.Refresh()
        if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
        $process.Dispose()
    }
}
