param(
    [string]$Exe = 'cache/phase7-inline/ordinary/ReleaseFast/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-inline/native',
    [string[]]$Shells = @('pwsh', 'powershell'),
    [string[]]$Cases = @('lf', 'crlf-blank-trailing', 'edit-selection', 'escape', 'resize-focus-shift-enter'),
    [switch]$WindowsPowerShellLegacy,
    [switch]$Capture
)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$encoding = [Text.UTF8Encoding]::new($false)
$results = @()
foreach ($shell in $Shells) {
    foreach ($case in $Cases) {
        $run = Join-Path $root "$shell/$case"
        New-Item -ItemType Directory -Force $run | Out-Null
        $first = "[IO.File]::AppendAllText('sentinel.txt','A')"
        $commands = @($first, "Write-Output 'café λ'", "[IO.File]::AppendAllText('sentinel.txt','B')", "[IO.File]::WriteAllText('done.txt','DONE')")
        if ($case -eq 'edit-selection') { $commands[0] = $first.Replace("'A'", "'X'") }
        if ($case -eq 'crlf-blank-trailing') { $commands = @($commands[0], '', $commands[1], $commands[2], $commands[3], '') }
        $payload = $commands -join $(if ($case -eq 'crlf-blank-trailing') { "`r`n" } else { "`n" })
        [IO.File]::WriteAllText((Join-Path $run 'synthetic.txt'), $payload, $encoding)
        # This is an explicit application-owned paste experiment, not Fano's
        # managed paste path. No production/default binding is changed.
        $config = [IO.File]::ReadAllText('config/default.toml').Replace('paste_mode = "auto"', 'paste_mode = "review"').Replace('confirm_close_busy = true', 'confirm_close_busy = false')
        $config = [regex]::Replace($config, '(?m)^\[keybindings\]\r?$', "[keybindings]`n'ctrl+v' = 'none'`n'shift+end' = 'none'")
        if ($shell -eq 'powershell') { $config += "`n[profiles.powershell]`nshell = 'powershell'`n" }
        if ($shell -eq 'powershell' -and $WindowsPowerShellLegacy) {
            $moduleRoots = (Join-Path $env:ProgramFiles 'WindowsPowerShell/Modules') + ';' + (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/Modules')
            $config += "`n[profiles.powershell.env]`nPSModulePath = '$moduleRoots'`n"
        }
        $configPath = Join-Path $run 'config.toml'
        [IO.File]::WriteAllText($configPath, $config, $encoding)
        $setup = @'
$ErrorActionPreference = 'Stop'
Import-Module PSReadLine -ErrorAction Stop
Set-PSReadLineOption -HistorySavePath './isolated-history.txt' -HistorySaveStyle SaveNothing -EditMode Windows
if ((Get-Command Set-PSReadLineOption).Parameters.ContainsKey('PredictionSource')) { Set-PSReadLineOption -PredictionSource None }
# Fail closed BEFORE a prompt/input loop. Substitute only the installed
# module's documented-in-source internal fallback, never system clipboard APIs.
$flags = [Reflection.BindingFlags]'NonPublic,Static'
$clip = [Microsoft.PowerShell.PSConsoleReadLine].Assembly.GetType('Microsoft.PowerShell.Internal.Clipboard', $true)
$supported = $clip.GetField('_clipboardSupported', $flags)
$internal = $clip.GetField('_internalClipboard', $flags)
if (-not $supported -or -not $internal) { throw 'Installed PSReadLine lacks safe in-process test clipboard' }
$supported.SetValue($null, $false)
$internal.SetValue($null, [IO.File]::ReadAllText((Join-Path (Get-Location) 'synthetic.txt'), [Text.Encoding]::UTF8))
if ($supported.GetValue($null) -ne $false) { throw 'Clipboard isolation failed' }
$binding = Get-PSReadLineKeyHandler | Where-Object Key -eq 'Ctrl+v' | Select-Object -First 1
if ($binding.Function -ne 'Paste') { throw 'Ctrl+V does not invoke the installed built-in Paste command' }
$sha = [Security.Cryptography.SHA256]::Create()
try { $hash = [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes([Microsoft.PowerShell.PSConsoleReadLine].Assembly.Location))).Replace('-', '') } finally { $sha.Dispose() }
@{ PowerShell = $PSVersionTable.PSVersion.ToString(); PSReadLine = (Get-Module PSReadLine).Version.ToString(); PasteHandler = $binding.Function; Provider = 'in-process internal fallback; no OS clipboard'; AssemblySha256 = $hash } | ConvertTo-Json | Set-Content info.json
$global:FanoNativeSample = 0
Set-PSReadLineKeyHandler -Chord F8 -ScriptBlock {
    $line = $null; $cursor = 0
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
    [IO.File]::WriteAllText(('buffer-' + $global:FanoNativeSample + '.txt'), $line, [Text.UTF8Encoding]::new($false))
    $global:FanoNativeSample++
}
function global:prompt { 'FANO_NATIVE_PASTE_READY> ' }
'@
        $setupPath = Join-Path $run 'setup.ps1'
        [IO.File]::WriteAllText($setupPath, $setup, $encoding)
        $steps = [Collections.Generic.List[string]]::new()
        $steps.Add('wait_text_strict FANO_NATIVE_PASTE_READY> 15000')
        $steps.Add('send_hotkey 56 2') # Real Ctrl+V routed through Fano and ConPTY.
        $steps.Add('wait_ms 150')
        $steps.Add('snapshot_modal ' + (Join-Path $run 'pasted.txt'))
        $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
        $steps.Add('send_hotkey 77 0')
        $steps.Add('wait_file ' + (Join-Path $run 'buffer-0.txt'))
        if ($Capture) { $steps.Add('capture_frame ' + (Join-Path $run 'native.bmp')) }
        if ($case -eq 'edit-selection') {
            $steps.Add('send_hotkey 41 2') # Native Ctrl+A selects the input.
            $replacement = ($commands -join '; ').Replace("'X'", "'A'")
            if ($WindowsPowerShellLegacy) {
                # PSReadLine 2.0 uses legacy VT input rather than mode 9001.
                # Exercise the actual WM_CHAR path, not a synthetic VK_PACKET.
                foreach ($unit in $replacement.ToCharArray()) { $steps.Add('wm_char_u16 ' + ([int]$unit).ToString('X')) }
            } else { $steps.Add('type_ui ' + $replacement) }
        }
        if ($case -eq 'resize-focus-shift-enter') {
            $steps.Add('resize 620 430')
            $steps.Add('focus 0')
            $steps.Add('wait_ms 100')
            $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
            $steps.Add('focus 1')
            $steps.Add('resize 1080 660')
            $steps.Add('send_hotkey D 1') # Native AddLine, never submission.
        }
        if ($case -eq 'escape') { $steps.Add('send_hotkey 1B 0') }
        $steps.Add('send_hotkey 77 0')
        $steps.Add('wait_file ' + (Join-Path $run 'buffer-1.txt'))
        $steps.Add('assert_no_file ' + (Join-Path $run 'sentinel.txt'))
        if ($case -ne 'escape') {
            $steps.Add('send_hotkey D 0')
            $steps.Add('wait_file ' + (Join-Path $run 'done.txt'))
        }
        $steps.Add('quit')
        $script = Join-Path $run 'input.script'
        [IO.File]::WriteAllLines($script, $steps, $encoding)
        # ExecutionPolicy is scoped to this isolated process, never persisted.
        $argv = @('--test-hidden', '--config', $configPath, '--profile', $shell, '--shell-args', ('-NoLogo -NoProfile -ExecutionPolicy Bypass -NoExit -File "' + $setupPath + '"'), '--test-script', $script)
        $line = ($argv | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
        $process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory $run -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $run 'stderr.txt')
        try {
            if (-not $process.WaitForExit(30000)) { throw "Native paste timeout: $shell/$case" }
            if ($process.ExitCode -ne 0) { throw "Native paste exit $($process.ExitCode): $shell/$case" }
        } finally {
            $process.Refresh()
            if (-not $process.HasExited) { & taskkill.exe /PID $process.Id /T /F | Out-Null }
            $process.Dispose()
        }
        $state = [IO.File]::ReadAllText((Join-Path $run 'pasted.txt'))
        if (-not $state.Contains('OPEN=false') -or -not $state.Contains('BRACKETED=false')) { throw 'Unexpected dialog or bracketed negotiation in native experiment' }
        $expected = $payload.Replace("`r", '')
        if ([IO.File]::ReadAllText((Join-Path $run 'buffer-0.txt')) -cne $expected) { throw 'Built-in Paste did not retain the complete normalized multiline block' }
        if ($case -eq 'edit-selection') { $expected = ($commands -join '; ').Replace("'X'", "'A'") }
        if ($case -eq 'resize-focus-shift-enter') { $expected += "`n" }
        if ($case -eq 'escape') { $expected = '' }
        if ([IO.File]::ReadAllText((Join-Path $run 'buffer-1.txt')) -cne $expected) { throw "Native edit/cancel/resize result incorrect: $shell/$case" }
        if ($case -ne 'escape' -and [IO.File]::ReadAllText((Join-Path $run 'sentinel.txt')) -cne 'AB') { throw 'Native submission did not execute exactly once in order' }
        $info = Get-Content (Join-Path $run 'info.json') -Raw | ConvertFrom-Json
        $results += [pscustomobject]@{ Shell = $shell; Case = $case; PowerShell = $info.PowerShell; PSReadLine = $info.PSReadLine; BuiltInHandler = $info.PasteHandler; OsClipboardAccessed = $false; NoExecutionBeforeEnter = $true; ApplicationOwnedNotManagedPaste = $true; Passed = $true; BuildSha256 = (Get-FileHash $exePath).Hash }
        $results | ConvertTo-Json | Set-Content (Join-Path $root 'results.json')
        Write-Output "NATIVE_PASTE $shell $case PASS (in-process clipboard substitute)"
    }
}
