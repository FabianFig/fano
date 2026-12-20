param(
    [string]$Exe = 'cache/phase6-shortcuts/ordinary-Debug/bin/fano.exe',
    [string]$OutDir = 'cache/phase6-shortcuts/keyboard-focused'
)
$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$exePath = (Resolve-Path $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$scriptPath = Join-Path $root 'keyboard.script'
$layout = Join-Path $root 'keyboard.layout.txt'
$snapshot = Join-Path $root 'keyboard.snap.txt'
@"
wait_ms 450
send_hotkey 54 3
wait_ms 450
type set "MK=HK_"
enter
type echo %MK%NEW_TAB_OK
enter
wait_text_strict HK_NEW_TAB_OK 6000
send_hotkey 45 3
wait_ms 450
type set "MK=HK_"
enter
type echo %MK%SPLIT_RIGHT_OK
enter
wait_text_strict HK_SPLIT_RIGHT_OK 6000
send_hotkey 25 5
wait_ms 100
send_hotkey 31 3
wait_ms 150
key_u16 40
type MK_ALTGR_LITERAL
enter
wait_text_strict @MK_ALTGR_LITERAL 5000
snapshot_layout $layout
snapshot $snapshot
quit
"@ | Set-Content -LiteralPath $scriptPath -Encoding UTF8
$arguments = @('--test-hidden', '--no-config', '--profile', 'cmd', '--test-script', $scriptPath)
$quoted = ($arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
$proc = Start-Process -FilePath $exePath -ArgumentList $quoted -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -PassThru
if (-not $proc.WaitForExit(25000)) {
    & taskkill.exe /PID $proc.Id /T /F | Out-Null
    throw 'Keyboard fixture timed out.'
}
$layoutText = Get-Content -LiteralPath $layout -Raw
$snapshotText = Get-Content -LiteralPath $snapshot -Raw
if ($proc.ExitCode -ne 0 -or -not $layoutText.Contains('TABS=2 SESSIONS=3 ACTIVE_TAB_ID=1') -or -not $snapshotText.Contains('@MK_ALTGR_LITERAL')) {
    throw "Keyboard fixture failed (exit=$($proc.ExitCode))."
}
Write-Output 'PHASE6_KEYBOARD_HOTKEY_ALTGR PASS'
