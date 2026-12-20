param(
    [string]$Exe = 'cache/phase7-acceptance/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-acceptance/interactive',
    [string]$Hook = 'shell-integration/powershell/fano.ps1',
    [switch]$Capture
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$hookPath = (Resolve-Path -LiteralPath $Hook).Path
$pwshPath = (Get-Command pwsh -ErrorAction Stop).Source
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$results = @()
foreach ($case in @(
    @{ Name = 'both-on'; Receiver = $true; Shell = $true },
    @{ Name = 'receiver-off'; Receiver = $false; Shell = $true },
    @{ Name = 'shell-off'; Receiver = $true; Shell = $false }
)) {
    $run = Join-Path $root $case.Name
    New-Item -ItemType Directory -Force $run | Out-Null
    $configPath = Join-Path $run 'config.toml'
    $config = [IO.File]::ReadAllText((Join-Path (Get-Location) 'config/default.toml'))
    $config = $config.Replace('enabled = false # OSC 133', 'enabled = true # OSC 133')
    $config = $config.Replace('confirm_close_busy = true', 'confirm_close_busy = false')
    if ($case.Receiver) { $config = $config.Replace('command_text = false', 'command_text = true') }
    [IO.File]::WriteAllText($configPath, $config, [Text.UTF8Encoding]::new($false))
    $setup = @'
Import-Module PSReadLine -ErrorAction Stop
Set-PSReadLineOption -HistorySavePath '__HISTORY__' -HistorySaveStyle SaveNothing -PredictionSource None
$global:FanoValidationCalls = 0
Set-PSReadLineOption -CommandValidationHandler { param($ast) $global:FanoValidationCalls++ }
$global:FanoPromptCounter = 0
function global:prompt { $global:FanoPromptCounter++; 'FANO_PROMPT_' + $global:FanoPromptCounter + '> ' }
$beforeKey = (Get-PSReadLineKeyHandler -Chord Enter).Function
. '__HOOK__'
Enable-FanoShellIntegration
if ((Get-PSReadLineKeyHandler -Chord Enter).Function -ne $beforeKey) { throw 'Hook changed Enter binding' }
[IO.File]::WriteAllText('versions.json', ([pscustomobject]@{ PowerShell = $PSVersionTable.PSVersion.ToString(); PSReadLine = (Get-Module PSReadLine).Version.ToString(); EnterBefore = $beforeKey; EnterAfter = (Get-PSReadLineKeyHandler -Chord Enter).Function } | ConvertTo-Json))
[Console]::WriteLine('FANO_PSRL_VERSION_' + (Get-Module PSReadLine).Version + '_ENTER_' + $beforeKey)
'@
    $setup = $setup.Replace('__HISTORY__', (Join-Path $run 'isolated-history.txt').Replace("'", "''")).Replace('__HOOK__', $hookPath.Replace("'", "''"))
    $setupPath = Join-Path $run 'setup.ps1'
    [IO.File]::WriteAllText($setupPath, $setup, [Text.UTF8Encoding]::new($false))
    $unicodeCommand = "Write-Output ('FANO_UNICODE_'+'a;b café 東京')"
    $manualCommand = "Write-Output ('FANO_MANUAL_'+'OK')"
    $steps = [Collections.Generic.List[string]]::new()
    $steps.Add('wait_text_strict FANO_PROMPT_1> 15000')
    $prompt = 1
    function Add-Input([string]$text) {
        $steps.Add('type ' + $text)
        $steps.Add('enter')
    }
    function Add-Command([string]$text, [int]$nextPrompt) {
        Add-Input $text
        $steps.Add("wait_text_strict FANO_PROMPT_$nextPrompt> 10000")
    }
    Add-Command $(if ($case.Shell) { 'Enable-FanoShellIntegration -ReportCommandText' } else { "Write-Output ('FANO_OPTION_'+'OFF')" }) (++$prompt)
    Add-Command $unicodeCommand (++$prompt)
    $steps.Add('exec_action open_command_history')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'unicode-history.txt'))
    $steps.Add('send_hotkey 1B 0')
    if ($case.Shell) {
        Add-Command '$global:__FanoReportCommandText = $true' (++$prompt)
    } else {
        Add-Command "Write-Output ('FANO_NO_MANUAL_'+'OPTIN')" (++$prompt)
    }
    Add-Command $manualCommand (++$prompt)
    $steps.Add('exec_action open_command_history')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'manual-history.txt'))
    $steps.Add('send_hotkey 1B 0')
    Add-Command 'cmd.exe /c exit 7' (++$prompt)
    $steps.Add('exec_action open_command_history')
    $steps.Add('send_hotkey 26 0')
    $steps.Add('exec_action inspect_history_selection')
    if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'native-result.bmp')) }
    $steps.Add('snapshot_modal ' + (Join-Path $run 'native-result.txt'))
    $steps.Add('send_hotkey 1B 0')
    Add-Command "Write-Output ('FANO_STALE_' + `$LASTEXITCODE)" (++$prompt)
    $steps.Add('wait_text_strict FANO_STALE_7 10000')
    $steps.Add('exec_action open_command_history')
    $steps.Add('send_hotkey 26 0')
    $steps.Add('exec_action inspect_history_selection')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'powershell-result.txt'))
    $steps.Add('send_hotkey 1B 0')
    Add-Command 'Set-PSReadLineKeyHandler -Chord Enter -Function ValidateAndAcceptLine' (++$prompt)
    Add-Command "Write-Output ('FANO_VALIDATED_' + `$global:FanoValidationCalls)" (++$prompt)
    $steps.Add('wait_text_strict FANO_VALIDATED_1 10000')
    $steps.Add('exec_action open_command_history')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'validated-history.txt'))
    $steps.Add('send_hotkey 1B 0')
    $multiCommand = "Write-Output ('FANO_MULTI_'+'ONE'); Write-Output ('FANO_MULTI_'+'TWO')"
    Add-Command $multiCommand (++$prompt)
    $steps.Add('exec_action open_command_history')
    $steps.Add('snapshot_modal ' + (Join-Path $run 'whole-line-history.txt'))
    $steps.Add('send_hotkey 1B 0')
    if ($case.Receiver -and $case.Shell) {
        Add-Command 'Enable-FanoShellIntegration -ReportCommandText:$false' (++$prompt)
        $offCommand = "Write-Output ('FANO_SHELL_OFF_'+'OK')"
        Add-Command $offCommand (++$prompt)
        $steps.Add('exec_action open_command_history')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'shell-optout.txt'))
        $steps.Add('send_hotkey 1B 0')
        Add-Command 'Enable-FanoShellIntegration -ReportCommandText' (++$prompt)
        Add-Command "[IO.File]::WriteAllText('config.toml', [IO.File]::ReadAllText('config.toml').Replace('command_text = true','command_text = false'))" (++$prompt)
        $steps.Add('exec_action reload_config')
        $receiverOff = "Write-Output ('FANO_RECEIVER_OFF_'+'OK')"
        Add-Command $receiverOff (++$prompt)
        $steps.Add('exec_action open_command_history')
        $steps.Add('send_hotkey 26 0')
        $steps.Add('exec_action inspect_history_selection')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'receiver-optout.txt'))
        $steps.Add('send_hotkey 1B 0')
        Add-Command "[IO.File]::WriteAllText('config.toml', [IO.File]::ReadAllText('config.toml').Replace('command_text = false','command_text = true'))" (++$prompt)
        $steps.Add('exec_action reload_config')
        $receiverOn = "Write-Output ('FANO_RELOADED_'+'OK')"
        Add-Command $receiverOn (++$prompt)
        $steps.Add('exec_action open_command_history')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'receiver-reenabled.txt'))
        $steps.Add('send_hotkey 1B 0')
        $longCommand = "Write-Output ('FANO_LONG_'+'" + ('x' * 260) + "')"
        Add-Command $longCommand (++$prompt)
        $steps.Add('exec_action open_command_history')
        $steps.Add('send_hotkey 26 0')
        $steps.Add('exec_action inspect_history_selection')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'overlong.txt'))
        $steps.Add('send_hotkey 1B 0')
        Add-Command "[IO.File]::WriteAllText('config.toml', [IO.File]::ReadAllText('config.toml').Replace('enabled = true # OSC 133','enabled = false # OSC 133'))" (++$prompt)
        $steps.Add('exec_action reload_config')
        $steps.Add('exec_action open_command_history')
        if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'integration-disabled.bmp')) }
        $steps.Add('snapshot_modal ' + (Join-Path $run 'integration-disabled.txt'))
    } else {
        $steps.Add('exec_action open_command_history')
    }
    $steps.Add('snapshot ' + (Join-Path $run 'terminal.txt'))
    $steps.Add('quit')
    $scriptPath = Join-Path $run 'input.script'
    [IO.File]::WriteAllLines($scriptPath, $steps, [Text.UTF8Encoding]::new($false))
    $shellArgs = '-NoLogo -NoProfile -NoExit -File "' + $setupPath + '"'
    $argsList = @('--test-hidden', '--config', $configPath, '--profile', 'pwsh', '--shell', $pwshPath, '--shell-args', $shellArgs, '--test-script', $scriptPath)
    $line = ($argsList | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
    $process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory $run -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $run 'stderr.txt')
    try {
        if (-not $process.WaitForExit(75000)) { throw 'Interactive PowerShell fixture timed out' }
        if ($process.ExitCode -ne 0) { throw "Interactive fixture exit $($process.ExitCode)" }
        $unicode = [IO.File]::ReadAllText((Join-Path $run 'unicode-history.txt'))
        $manual = [IO.File]::ReadAllText((Join-Path $run 'manual-history.txt'))
        $expectText = $case.Receiver -and $case.Shell
        if ($unicode.Contains($unicodeCommand) -ne $expectText) { throw "$($case.Name): accepted Unicode command text admission mismatch" }
        if ($manual.Contains($manualCommand) -ne $expectText) { throw "$($case.Name): manual shell flag did not follow accepted-line path" }
        $validated = [IO.File]::ReadAllText((Join-Path $run 'validated-history.txt'))
        if ($expectText -and -not $validated.Contains('FANO_VALIDATED_')) { throw 'Validated input text missing' }
        $native = [IO.File]::ReadAllText((Join-Path $run 'native-result.txt'))
        $ps = [IO.File]::ReadAllText((Join-Path $run 'powershell-result.txt'))
        if (-not $native.Contains('Reported status: 1') -or -not $ps.Contains('Reported status: 0')) { throw 'Normalized status or stale native-code presentation mismatch' }
        if (-not $native.Contains('PowerShell uses 0/1')) { throw 'Missing normalized status qualification' }
        $versions = Get-Content (Join-Path $run 'versions.json') -Raw | ConvertFrom-Json
        if ($versions.EnterBefore -ne $versions.EnterAfter) { throw 'Default Enter binding was changed' }
        $whole = [IO.File]::ReadAllText((Join-Path $run 'whole-line-history.txt'))
        if ($whole.Contains($multiCommand) -ne $expectText) { throw 'Whole accepted line admission mismatch' }
        if ($expectText) {
            if ([IO.File]::ReadAllText((Join-Path $run 'shell-optout.txt')).Contains($offCommand)) { throw 'Shell reporting opt-out failed' }
            $optout = [IO.File]::ReadAllText((Join-Path $run 'receiver-optout.txt'))
            if ($optout.Contains($receiverOff) -or -not $optout.Contains('Off; set shell_integration.command_text')) { throw 'Receiver reload opt-out failed' }
            if (-not [IO.File]::ReadAllText((Join-Path $run 'receiver-reenabled.txt')).Contains($receiverOn)) { throw 'Receiver reload opt-in failed' }
            if (-not [IO.File]::ReadAllText((Join-Path $run 'overlong.txt')).Contains('Command: (not reported)')) { throw 'Overlong command was retained' }
            $disabled = [IO.File]::ReadAllText((Join-Path $run 'integration-disabled.txt'))
            if (-not $disabled.Contains('Shell integration is disabled') -or -not $disabled.Contains('command_text = true')) { throw 'Disabled integration opt-in guidance missing' }
        }
        $results += [pscustomobject]@{ Case = $case.Name; Passed = $true; BuildSha256 = (Get-FileHash $exePath).Hash; HookSha256 = (Get-FileHash $hookPath).Hash; PowerShell = $versions.PowerShell; PSReadLine = $versions.PSReadLine; Enter = $versions.EnterAfter; Endpoint = 'Real interactive PSReadLine input through ConPTY, Ghostty callback, admission, history and inspection; no injected OSC or validation-handler invocation' }
        $results | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
    } finally {
        $process.Refresh()
        if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
        $process.Dispose()
    }
    Write-Output "POWERSHELL_ACCEPTANCE $($case.Name) PASS"
}
