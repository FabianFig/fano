param(
    [string]$Exe = 'cache/phase7-paste/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-paste/interactive',
    [string[]]$Shells = @('pwsh', 'wsl-fish', 'git-bash'),
    [switch]$Capture,
    [switch]$WindowsPowerShellLegacy,
    [switch]$WithShellIntegration
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$repo = (Get-Location).Path
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$encoding = [Text.UTF8Encoding]::new($false)
$results = @()
function Quoted([string]$value) { '"' + $value.Replace('"', '\"') + '"' }
function Run-Fixture([string]$run, [string]$profile, [string]$shellPath, [string]$shellArgs, [string[]]$steps, [string]$mode, [string]$profileMode = '') {
    $config = [IO.File]::ReadAllText((Join-Path $repo 'config/default.toml')).Replace('paste_mode = "auto"', "paste_mode = `"$mode`"").Replace('confirm_unsafe_paste = true', 'confirm_unsafe_paste = false').Replace('confirm_close_busy = true', 'confirm_close_busy = false')
    if ($WithShellIntegration -and $profile -eq 'pwsh') { $config = $config.Replace('enabled = false # OSC 133', 'enabled = true # OSC 133').Replace('command_text = false', 'command_text = true') }
    if ($profile -eq 'powershell') { $config += "`n[profiles.powershell]`nshell = 'powershell'`n" }
    if ($profile -eq 'powershell' -and $WindowsPowerShellLegacy) {
        $moduleRoots = (Join-Path $env:ProgramFiles 'WindowsPowerShell/Modules') + ';' + (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/Modules')
        $config += "`n[profiles.powershell.env]`nPSModulePath = '$moduleRoots'`n"
    }
    if ($profileMode) {
        $table = '(?m)^\[profiles\.' + [regex]::Escape($profile) + '\]\r?$'
        $config = [regex]::Replace($config, $table, ('$0' + "`npaste_mode = `"$profileMode`""))
    }
    [IO.File]::WriteAllText((Join-Path $run 'config.toml'), $config, $encoding)
    $script = Join-Path $run 'input.script'
    [IO.File]::WriteAllLines($script, $steps, $encoding)
    # Named-profile policy follows the session's profile identity. --shell
    # deliberately changes that identity to its executable basename in Fano.
    $argv = @('--test-hidden', '--config', (Join-Path $run 'config.toml'), '--profile', $profile, '--shell-args', $shellArgs, '--test-script', $script)
    # Redirecting the host's stderr changes MSYS/WSL tty detection and can route
    # application negotiation outside ConPTY. Match a normal GUI host launch.
    $start = @{ FilePath = $exePath; ArgumentList = (($argv | ForEach-Object { Quoted $_ }) -join ' '); WorkingDirectory = $run; WindowStyle = 'Hidden'; PassThru = $true }
    if ($profile -in @('pwsh', 'powershell', 'cmd')) { $start.RedirectStandardError = Join-Path $run 'stderr.txt' }
    $process = Start-Process @start
    try {
        if (-not $process.WaitForExit(45000)) { throw "Paste fixture timeout: $run" }
        if ($process.ExitCode -ne 0) { throw "Paste fixture exit $($process.ExitCode): $run" }
    } finally {
        $process.Refresh()
        if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
        $process.Dispose()
    }
}
foreach ($shell in $Shells) {
    $shellRoot = Join-Path $root $shell
    New-Item -ItemType Directory -Force $shellRoot | Out-Null
    $setup = switch ($shell) {
        'pwsh' {
            @'
Import-Module PSReadLine -ErrorAction Stop
Set-PSReadLineOption -HistorySavePath './isolated-history.txt' -HistorySaveStyle SaveNothing -PredictionSource None
Set-PSReadLineKeyHandler -Chord F8 -ScriptBlock {
    $line = $null; $cursor = 0
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
    [IO.File]::WriteAllText('native-buffer.txt', $line)
}
function global:prompt { 'FANO_PASTE_READY> ' }
[Console]::WriteLine('PSReadLine=' + (Get-Module PSReadLine).Version + ' PowerShell=' + $PSVersionTable.PSVersion)
'@
        }
        'powershell' {
            @'
Import-Module PSReadLine -ErrorAction Stop
Set-PSReadLineOption -HistorySavePath './isolated-history.txt' -HistorySaveStyle SaveNothing
function global:prompt { 'FANO_PASTE_READY> ' }
[Console]::WriteLine('PSReadLine=' + (Get-Module PSReadLine).Version + ' PowerShell=' + $PSVersionTable.PSVersion)
'@
        }
        'cmd' {
            "@echo off`r`nchcp 65001 >nul`r`nprompt FANO_PASTE_READY`$G `r`n"
        }
        'git-bash' {
            @'
unset HISTFILE
HISTSIZE=0
HISTFILESIZE=0
export INPUTRC=/dev/null
PS1='FANO_PASTE_READY> '
bind -x '"\e[19~":printf "%s" "$READLINE_LINE" > native-buffer.txt'
printf 'Bash=%s\n' "$BASH_VERSION"
printf 'FANO_PASTE_READY> '
'@
        }
        'wsl-fish' {
            @'
set -g fish_history ''
set -g fish_greeting ''
function fish_prompt
    printf 'FANO_PASTE_READY> '
end
bind \e\[19~ 'commandline > native-buffer.txt'
fish --version
printf 'TERM=%s\n' $TERM > shell-info.txt
tty >> shell-info.txt
'@
        }
        default { throw "Unsupported fixture shell $shell" }
    }
    $setupPath = Join-Path $shellRoot "setup.$(if ($shell -in @('pwsh', 'powershell')) { 'ps1' } elseif ($shell -eq 'cmd') { 'cmd' } elseif ($shell -eq 'wsl-fish') { 'fish' } else { 'bash' })"
    if ($WithShellIntegration -and $shell -eq 'pwsh') {
        $hook = (Resolve-Path shell-integration/powershell/fano.ps1).Path.Replace("'", "''")
        $setup += "`n. '$hook'`nEnable-FanoShellIntegration -ReportCommandText`n"
    }
    [IO.File]::WriteAllText($setupPath, $setup.Replace("`r`n", "`n"), $encoding)
    switch ($shell) {
        'pwsh' { $shellPath = (Get-Command pwsh).Source; $shellArgs = '-NoLogo -NoProfile -NoExit -File "' + $setupPath + '"' }
        'powershell' { $shellPath = (Get-Command powershell.exe).Source; $shellArgs = '-NoLogo -NoProfile -ExecutionPolicy Bypass -NoExit -File "' + $setupPath + '"' }
        'cmd' { $shellPath = (Get-Command cmd.exe).Source; $shellArgs = '/d /k "' + $setupPath + '"' }
        'git-bash' { $shellPath = 'C:/Program Files/Git/bin/bash.exe'; $shellArgs = '--noprofile --rcfile "' + $setupPath.Replace('\', '/') + '" -i' }
        'wsl-fish' {
            $shellPath = (Get-Command wsl.exe).Source
            $linuxSetup = (& wsl.exe -e wslpath -a $setupPath).Trim()
            if ($LASTEXITCODE -ne 0) { throw 'wslpath failed' }
            $xdgRoot = Join-Path $shellRoot 'xdg'
            New-Item -ItemType Directory -Force (Join-Path $xdgRoot 'config'), (Join-Path $xdgRoot 'data'), (Join-Path $xdgRoot 'cache') | Out-Null
            $linuxXdg = (& wsl.exe -e wslpath -a $xdgRoot).Trim()
            if ($LASTEXITCODE -ne 0) { throw 'wslpath failed' }
            # --no-config also suppresses fish's standard bracketed-paste
            # initialization. Load installed defaults with private XDG roots.
            $shellArgs = '-e env fish_history= ' + (Quoted "XDG_CONFIG_HOME=$linuxXdg/config") + ' ' + (Quoted "XDG_DATA_HOME=$linuxXdg/data") + ' ' + (Quoted "XDG_CACHE_HOME=$linuxXdg/cache") + ' fish -C "source ' + $linuxSetup + '" -i'
        }
    }
    $probe = Join-Path $shellRoot 'probe'
    New-Item -ItemType Directory -Force $probe | Out-Null
    Run-Fixture $probe $shell $shellPath $shellArgs @('exec_action start_capture', 'wait_ms 500', ('snapshot ' + (Join-Path $probe 'startup.txt')), 'wait_text_strict FANO_PASTE_READY> 15000', 'wait_ms 200', ('snapshot_modal ' + (Join-Path $probe 'mode.txt')), 'exec_action stop_capture', ('snapshot_capture ' + (Join-Path $probe 'transport.fanocap')), 'exec_action discard_capture', 'quit') 'auto'
    $probeText = [IO.File]::ReadAllText((Join-Path $probe 'mode.txt'))
    $native = $probeText.Contains('BRACKETED=true')
    foreach ($case in @(
        @{ Name = 'review-lf'; Mode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $false },
        @{ Name = 'review-crlf-blank-trailing'; Mode = 'review'; Newline = "`r`n"; Trailing = "`r`n`r`n"; Cancel = $false },
        @{ Name = 'review-cancel'; Mode = 'review'; Newline = "`n"; Trailing = "`n"; Cancel = $true },
        @{ Name = 'review-single'; Mode = 'review'; Newline = '; '; Trailing = ''; Cancel = $false; Single = $true },
        @{ Name = 'review-focus-cancel'; Mode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $true; Cause = 'focus' },
        @{ Name = 'review-reload-cancel'; Mode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $true; Cause = 'reload' },
        @{ Name = 'review-edit'; Mode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $false; Edit = $true },
        @{ Name = 'review-modifiers'; Mode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $false; Modifiers = $true },
        @{ Name = 'profile-direct'; Mode = 'review'; ProfileMode = 'direct'; Newline = "`n"; Trailing = "`n"; Cancel = $false },
        @{ Name = 'profile-review'; Mode = 'direct'; ProfileMode = 'review'; Newline = "`n"; Trailing = ''; Cancel = $false },
        @{ Name = 'auto'; Mode = 'auto'; Newline = "`n"; Trailing = "`n"; Cancel = $false },
        @{ Name = 'direct'; Mode = 'direct'; Newline = "`r`n"; Trailing = "`r`n"; Cancel = $false }
    )) {
        if (($case.Cause -or $case.Edit -or $case.ProfileMode -or $case.Modifiers) -and $shell -ne 'pwsh') { continue }
        $run = Join-Path $shellRoot $case.Name
        New-Item -ItemType Directory -Force $run | Out-Null
        $commands = if ($shell -in @('pwsh', 'powershell')) {
            @("[IO.File]::AppendAllText('sentinel.txt','A')", "Write-Output 'café λ'", "[IO.File]::AppendAllText('sentinel.txt','B')", "[IO.File]::WriteAllText('done.txt','DONE')")
        } elseif ($shell -eq 'cmd') {
            @('(<nul set /p "=A") >> sentinel.txt', 'echo café λ', '(<nul set /p "=B") >> sentinel.txt', 'echo DONE> done.txt')
        } else { @('printf A >> sentinel.txt', "printf '%s\n' 'café λ'", 'printf B >> sentinel.txt', 'printf DONE > done.txt') }
        if ($shell -eq 'cmd' -and $case.Single) { $case.Newline = ' & ' }
        if ($case.Name.Contains('blank')) { $commands = @($commands[0], '', $commands[1], $commands[2], $commands[3]) }
        $payload = ($commands -join $case.Newline) + $case.Trailing
        if ($case.Edit) { $payload = $payload.Replace("sentinel.txt','A'", "sentinel.txt','X'") }
        $payloadPath = Join-Path $run 'paste.txt'
        [IO.File]::WriteAllText($payloadPath, $payload, $encoding)
        $effectiveMode = if ($case.ProfileMode) { $case.ProfileMode } else { $case.Mode }
        $held = $effectiveMode -eq 'review' -or $native
        $steps = [Collections.Generic.List[string]]::new()
        $steps.Add('wait_text_strict FANO_PASTE_READY> 15000')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'before.txt'))
        if ($case.Modifiers) {
            $steps.Add('send_hotkey 11 2')
            $steps.Add('send_hotkey 10 3')
        }
        $steps.Add('paste_file ' + $payloadPath)
        $steps.Add('wait_ms 200')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'pasted.txt'))
        if ($case.Modifiers) { $steps.Add('snapshot_layout ' + (Join-Path $run 'modifiers.txt')) }
        if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'pasted.bmp')) }
        if ($held) {
            $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
            if ($case.Edit) {
                $steps.Add('send_hotkey 41 2')
                $steps.Add('type_ui ' + ($commands -join '; '))
                $steps.Add('snapshot_modal ' + (Join-Path $run 'edited.txt'))
                if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'edited.bmp')) }
                $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
            }
            if ($native) {
                $steps.Add('send_hotkey 77 0') # Actual shell-native F8 buffer inspection.
                $steps.Add('wait_file ' + (Join-Path $run 'native-buffer.txt'))
            }
            if ($case.Cancel) {
                $steps.Add($(if ($case.Cause -eq 'focus') { 'focus 0' } elseif ($case.Cause -eq 'reload') { 'exec_action reload_config' } elseif ($native) { 'send_hotkey 43 2' } else { 'send_hotkey 1B 0' }))
                $steps.Add('wait_ms 100')
                $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
            } else { $steps.Add('send_hotkey D 0') }
        }
        if (-not $case.Cancel) { $steps.Add('wait_file ' + (Join-Path $run 'done.txt')) }
        $steps.Add('snapshot ' + (Join-Path $run 'terminal.txt'))
        $steps.Add('quit')
        Run-Fixture $run $shell $shellPath $shellArgs $steps.ToArray() $case.Mode $case.ProfileMode
        $state = [IO.File]::ReadAllText((Join-Path $run 'pasted.txt'))
        if (-not $state.Contains("PASTE_MODE=$effectiveMode ")) { throw 'Effective paste mode differs from requested valid configuration' }
        if ($state.Contains('BRACKETED=true') -ne $native) { throw 'Shell negotiation differed from probe' }
        $expectedOverlay = $effectiveMode -eq 'review' -and -not $native -and -not $case.Single
        if ($state.Contains('OPEN=true KIND=paste_review') -ne $expectedOverlay) { throw 'Paste routing did not match negotiated mode' }
        if (-not $case.Cancel -and [IO.File]::ReadAllText((Join-Path $run 'sentinel.txt')) -cne 'AB') { throw 'Block was not executed exactly once in order' }
        if ($case.Modifiers -and [IO.File]::ReadAllText((Join-Path $run 'modifiers.txt')) -notmatch 'mods=0x0(?:\s|$)') { throw 'Forwarded modifiers remained held during review' }
        if ($native -and -not $case.Single) {
            $inputBuffer = [IO.File]::ReadAllText((Join-Path $run 'native-buffer.txt'))
            if (-not $inputBuffer.Contains('sentinel.txt') -or -not $inputBuffer.Contains("café λ") -or -not $inputBuffer.Contains("`n")) { throw 'Native shell did not retain editable multiline input' }
        }
        $results += [pscustomobject]@{ Shell = $shell; Case = $case.Name; NegotiatedBracketed = $native; ReviewOverlay = $expectedOverlay; NoExecutionBeforeExplicitEnter = $held; Cancelled = $case.Cancel; SequentialExactlyOnce = (-not $case.Cancel); Passed = $true; ShellIntegration = [bool]$WithShellIntegration; BuildSha256 = (Get-FileHash $exePath).Hash }
        $results | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
        Write-Output "PASTE $shell $($case.Name) PASS native=$native overlay=$expectedOverlay"
    }
}
