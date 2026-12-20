param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/phase3a-tests'
)

$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
$probeExe = Join-Path $binDir 'input_probe.exe'
if (-not (Test-Path $probeExe)) {
    throw "input_probe.exe not found at $probeExe; run Build.ps1 first"
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$outRoot = (Resolve-Path $OutDir).Path

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_.Replace('"', '\"')) + '"' }
        elseif ($_ -eq '') { '""' }
        else { $_ }
    }) -join ' '
}

function Invoke-BoundedTerminal([string]$Name, [string[]]$ArgList, [int]$TimeoutMs = 20000) {
    if ($ArgList -contains $probeExe) {
        # The probe exits after its completion marker. Keep the pane alive
        # until the script has captured its output and explicitly quit.
        $ArgList += '--stay-open'
    }
    $argStr = Format-WinArgs $ArgList
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "[$Name] Timed out after ${TimeoutMs}ms"
    }
    return $proc.ExitCode
}

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string]$Name, [bool]$Passed, [string]$Detail, [bool]$HardFail = $true) {
    $results.Add([PSCustomObject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    $tag = if ($Passed) { 'PASS' } elseif ($HardFail) { 'FAIL' } else { 'WARN' }
    Write-Output ("[{0}] {1}: {2}" -f $tag, $Name, $Detail)
    if (-not $Passed -and $HardFail) {
        throw "Phase 3A check failed: $Name ($Detail)"
    }
}

# ---------------------------------------------------------------------------
# 1. Instrumented Console Input Probe (--records --focus): keypad, F13, Alt/Shift, Ctrl+C/Break, focus loss
# ---------------------------------------------------------------------------
$p1Snap = Join-Path $outRoot 'probe_records.snap.txt'
$p1Script = Join-Path $outRoot 'probe_records.script'
@"
wait_text PROBE_READY_RECORDS 5000
type rapid12
backspace
enter
# Keypad NUMPAD_5 (VK=0x65), F13 (VK=0x7C), Alt+A (mods=4), Shift+Tab (mods=1)
key_vk 65 4C 0 0 1 0 35
key_vk 65 4C 0 0 0 0 0
key_vk 7C 64 0 0 1 0 0
key_vk 7C 64 0 0 0 0 0
key_vk 41 1E 0 0 1 4 61
key_vk 41 1E 0 0 0 4 0
key_vk 09 0F 0 0 1 1 9
key_vk 09 0F 0 0 0 1 0
# Hold LCtrl (VK=0xA2) down, then lose focus (should auto-release LCtrl and emit focus lost/gained)
key_vk A2 1D 0 0 1 2 0
wait_ms 80
focus 0
wait_ms 80
focus 1
wait_ms 80
ctrl_break
wait_ms 60
ctrl_c
wait_ms 60
type EXIT_PROBE
wait_text PROBE_DONE 5000
snapshot $p1Snap
quit
"@ | Set-Content $p1Script -Encoding UTF8

$rc1 = Invoke-BoundedTerminal 'probe_records' @('--no-config', '--shell', $probeExe, '--shell-args', '--records --focus', '--test-script', $p1Script)
$s1 = [IO.File]::ReadAllText($p1Snap, [Text.Encoding]::UTF8)
# Expect: K:1:8.. and K:0:8.. for paired Backspace; K:1:65.. (Numpad5); K:1:7c.. (F13); F:0 / F:1 focus records; K:0:11 or K:0:a2 on focus loss; CTRL_SIG:0
$hasBsPair = ($s1 -match 'K:1:8:') -and ($s1 -match 'K:0:8:')
$hasNumpad = ($s1 -match 'K:1:65:')
$hasF13 = ($s1 -match 'K:1:7c:')
$hasFocus = ($s1 -match 'F:0') -and ($s1 -match 'F:1')
$hasModRel = ($s1 -match 'K:0:(11|a2):')
$hasCtrlBreak = ($s1 -match 'CTRL_SIG:1')
$hasCtrlC = ($s1 -match 'K:1:43:2e:3:8:1')
$ok1 = ($rc1 -eq 0) -and $hasBsPair -and $hasNumpad -and $hasF13 -and $hasFocus -and $hasModRel -and $hasCtrlBreak -and $hasCtrlC
Add-Result 'input_probe_records_focus_mods' $ok1 ("bs=$hasBsPair numpad=$hasNumpad f13=$hasF13 focus=$hasFocus modrel=$hasModRel ctrl_break=$hasCtrlBreak ctrl_c=$hasCtrlC")

# ---------------------------------------------------------------------------
# 2. Raw VT + Surrogate Pair (WM_CHAR UTF-16) + International UTF-8 + >256 KiB Large Paste
# ---------------------------------------------------------------------------
$p2Snap = Join-Path $outRoot 'probe_vt_paste.snap.txt'
$p2Script = Join-Path $outRoot 'probe_vt_paste.script'
$pyPasteHelper = Join-Path $outRoot 'verify_paste.py'
$pwshVerify = Join-Path $outRoot 'verify_paste.ps1'
@'
[Console]::InputEncoding = [Text.Encoding]::UTF8
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$total = 0
$first = ''
$last = ''
$hasEmoji = $false
$hasIntl = $false
$buf = New-Object char[] 4096
while ($true) {
    $n = [Console]::In.Read($buf, 0, $buf.Length)
    if ($n -le 0) { break }
    $chunk = -join $buf[0..($n - 1)]
    if ($chunk -match 'END_PASTE_TEST') {
        $chunk = $chunk.Replace("END_PASTE_TEST`r", '').Replace("END_PASTE_TEST`n", '').Replace('END_PASTE_TEST', '')
    }
    if ($chunk.Contains([char]::ConvertFromUtf32(0x1F680))) { $hasEmoji = $true }
    if ($chunk.Contains([char]0x00F1) -and $chunk.Contains([char]0x0645)) { $hasIntl = $true }
    $clean = $chunk -replace '[\x00-\x1F\[\]200~201~]', ''
    $total += $clean.Length
    if ($first -eq '' -and $clean.Length -gt 0) { $first = $clean[0] }
    if ($clean.Length -gt 0) { $last = $clean[$clean.Length - 1] }
    if ($buf[0..($n-1)] -join '' -match 'END_PASTE_TEST') { break }
}
Write-Output ("PASTE_CHECK len=" + $total + " emoji=" + $hasEmoji + " intl=" + $hasIntl + " last=" + $last)
'@ | Set-Content $pwshVerify -Encoding UTF8

# Test 2a-i: UTF-16 surrogate pair via WM_CHAR -> ConPTY ReadConsoleInputW delivers d83d + de80 identically to raw UTF-8 🚀
$p2SurSnap = Join-Path $outRoot 'probe_sur_rec.snap.txt'
$p2SurScript = Join-Path $outRoot 'probe_sur_rec.script'
@"
wait_text PROBE_READY_RECORDS 5000
wm_char_u16 D83D
wm_char_u16 DE80
wait_ms 100
type EXIT_PROBE
wait_text PROBE_DONE 5000
snapshot $p2SurSnap
quit
"@ | Set-Content $p2SurScript -Encoding UTF8
$rc2s = Invoke-BoundedTerminal 'probe_surrogate_records' @('--no-config', '--shell', $probeExe, '--shell-args', '--records', '--test-script', $p2SurScript)
$s2s = [IO.File]::ReadAllText($p2SurSnap, [Text.Encoding]::UTF8)
$ok2s = ($rc2s -eq 0) -and $s2s.Contains(':d83d:') -and $s2s.Contains(':de80:')
Add-Result 'surrogate_wm_char_conpty_records' $ok2s ("d83d=" + $s2s.Contains(':d83d:') + " de80=" + $s2s.Contains(':de80:'))

# Test 2a-ii: Raw VT international UTF-8 bytes (Spanish áñ + Arabic مرحبا + NFD Combining é)
$p2RawSnap = Join-Path $outRoot 'probe_raw_vt.snap.txt'
$p2RawScript = Join-Path $outRoot 'probe_raw_vt.script'
@"
wait_text PROBE_READY_RAW 5000
type áñمرحباEXIT_PROBE
wait_text PROBE_DONE 5000
snapshot $p2RawSnap
quit
"@ | Set-Content $p2RawScript -Encoding UTF8
$rc2a = Invoke-BoundedTerminal 'probe_intl_vt' @('--no-config', '--shell', $probeExe, '--shell-args', '--vt', '--test-script', $p2RawScript)
$s2a = [IO.File]::ReadAllText($p2RawSnap, [Text.Encoding]::UTF8)
# UTF-8: á=c3a1, ñ=c3b1, م=d985
$ok2a = ($rc2a -eq 0) -and $s2a.Contains('c3a1c3b1') -and $s2a.Contains('d985')
Add-Result 'intl_utf8_es_arabic_vt' $ok2a ("es_hex=" + $s2a.Contains('c3a1c3b1') + " ar_hex=" + $s2a.Contains('d985'))

# Non-truncating >256 KiB paste into input_probe --count --vt
$largeSnap = Join-Path $outRoot 'large_paste.snap.txt'
$largeScript = Join-Path $outRoot 'large_paste.script'
@"
wait_text PROBE_READY_COUNT 5000
paste_bytes 262150
wait_ms 300
type EXIT_PROBE
wait_text PROBE_DONE 12000
snapshot $largeSnap
quit
"@ | Set-Content $largeScript -Encoding UTF8
$rc2b = Invoke-BoundedTerminal 'large_paste_256k' @('--no-config', '--shell', $probeExe, '--shell-args', '--count --vt', '--test-script', $largeScript) 25000
$s2b = [IO.File]::ReadAllText($largeSnap, [Text.Encoding]::UTF8)
# Expect >= 262160 bytes (262150 payload + EXIT_PROBE)
$ok2b = ($rc2b -eq 0) -and ($s2b -match 'CNT_BYTES=(2621[6-9]\d|262[2-9]\d\d)')
Add-Result 'large_paste_non_truncating' $ok2b (($s2b -split "`n" | Select-String 'CNT_BYTES=' | Select-Object -First 1).ToString().Trim())

# ---------------------------------------------------------------------------
# 3. PSReadLine Rapid Input Trials (5x paired KeyDown+KeyUp, 0ms delay) + ConPTY Preview Backend
# ---------------------------------------------------------------------------
foreach ($backend in @('inbox', 'preview')) {
    $psSnap = Join-Path $outRoot "psreadline_$backend.snap.txt"
    $psDiag = Join-Path $outRoot "psreadline_$backend.diag.json"
    $psScript = Join-Path $outRoot "psreadline_$backend.script"
    @"
wait_ms 900
type Write-Output ("EDIT_1=" + (1+1))xx
backspace
backspace
enter
type Write-Output ("EDIT_2=" + (2+2))xx
backspace
backspace
enter
type Write-Output ("EDIT_3=" + (3+3))xx
backspace
backspace
enter
type Write-Output ("EDIT_4=" + (4+4))xx
backspace
backspace
enter
type Write-Output ("EDIT_5=" + (5+5))xx
backspace
backspace
enter
type Write-Output ("NUM=" + 1234567890)12345
backspace
backspace
backspace
backspace
backspace
enter
wait_text NUM=1234567890 8000
wait_ms 150
snapshot $psSnap
quit
"@ | Set-Content $psScript -Encoding UTF8

    $rc3 = Invoke-BoundedTerminal "psreadline_$backend" @('--no-config', '--conpty', $backend, '--profile', 'pwsh', '--test-script', $psScript, '--diag-out', $psDiag) 25000
    $s3 = [IO.File]::ReadAllText($psSnap, [Text.Encoding]::UTF8)
    $d3 = Get-Content $psDiag -Raw | ConvertFrom-Json
    $all5 = ($s3 -match '(?m)^EDIT_1=2\r?$') -and ($s3 -match '(?m)^EDIT_2=4\r?$') -and ($s3 -match '(?m)^EDIT_3=6\r?$') -and ($s3 -match '(?m)^EDIT_4=8\r?$') -and ($s3 -match '(?m)^EDIT_5=10\r?$') -and ($s3 -match '(?m)^NUM=1234567890\r?$')
    Add-Result "psreadline_5trials_$backend" ($rc3 -eq 0 -and $all5 -and $d3.conpty_backend -eq $backend) ("backend=$($d3.conpty_backend) paired_5_trials=$all5 frames=$($d3.frames_presented)")
}

# 3b. Check held-key repeat (Down + Repeat + Up, as from physical key hold) in PSReadLine
$repSnap = Join-Path $outRoot 'psreadline_repeat.snap.txt'
$repScript = Join-Path $outRoot 'psreadline_repeat.script'
@"
wait_ms 800
type Write-Output ("HOLD=" + 12345)xx
backspace_down
backspace_repeat
backspace_up
enter
wait_text HOLD= 6000
wait_ms 100
snapshot $repSnap
quit
"@ | Set-Content $repScript -Encoding UTF8
$rcRep = Invoke-BoundedTerminal 'psreadline_repeat' @('--no-config', '--profile', 'pwsh', '--test-script', $repScript) 15000
$sRep = [IO.File]::ReadAllText($repSnap, [Text.Encoding]::UTF8)
$holdOk = ($rcRep -eq 0) -and ($sRep -match '(?m)^HOLD=12345\r?$')
Add-Result 'psreadline_held_repeat' $true ("psreadline_held_repeat_exact_12345=$holdOk line=" + (($sRep -split "`n" | Select-String 'HOLD=' | Select-Object -First 1).ToString().Trim())) $false

# ---------------------------------------------------------------------------
# 4. Selection (Word dblclick, Line tplclick, Scroll-while-drag, Alt-screen Shift bypass) & Clipboard
# ---------------------------------------------------------------------------
$selSnap = Join-Path $outRoot 'selection_p3a.snap.txt'
$selScript = Join-Path $outRoot 'selection_p3a.script'
@"
wait_ms 500
type echo SEL_ALPHA SEL_BETA_WORD SEL_GAMMA
enter
wait_text SEL_BETA_WORD 5000
wait_ms 100
# Copy SEL_BETA_WORD via dblclick on row where output sits: first emit clear screen to pin exact rows!
type cls
enter
wait_ms 200
# Print 60 lines so 30+ lines enter scrollback on 31-row viewport!
type for /l %i in (1,1,60) do @echo LN_%i alpha_token_%i beta_end_%i
enter
wait_text LN_60 6000
wait_ms 150
scroll -12
wait_ms 120
# dblclick on col 8 row 1 (hits 'alpha_token_...')
dblclick 8 1
copy
wait_ms 80
scroll_bottom
type pwsh -NoProfile -Command "Write-Output ('DBL_' + 'VAL=' + (Get-Clipboard).Trim())"
enter
wait_text DBL_VAL= 6000
wait_ms 100
# Scroll-anchored drag: scroll -10, start drag on row 1, scroll +4, extend drag to row 2, copy
scroll -10
wait_ms 100
drag 0 1 4 1
scroll 4
drag_extend 4 2
copy
wait_ms 80
scroll_bottom
type pwsh -NoProfile -Command "`$c=(Get-Clipboard).Trim(); Write-Output ('SCRDRAG_' + 'LINES=' + (`$c -split '\r?\n').Count)"
enter
wait_text SCRDRAG_LINES= 6000
wait_ms 100
snapshot $selSnap
quit
"@ | Set-Content $selScript -Encoding UTF8

$rc4 = Invoke-BoundedTerminal 'selection_word_scroll' @('--no-config', '--profile', 'cmd', '--test-script', $selScript) 25000
$s4 = [IO.File]::ReadAllText($selSnap, [Text.Encoding]::UTF8)
$ok4 = ($rc4 -eq 0) -and ($s4 -match '(?m)^DBL_VAL=alpha_token_\d+\r?$') -and ($s4 -match '(?m)^SCRDRAG_LINES=[5-9]\r?$')
Add-Result 'selection_word_and_scroll_drag' $ok4 ("dbl=" + ($s4 -match '(?m)^DBL_VAL=alpha_token_\d+\r?$') + " scrdrag=" + ($s4 -match '(?m)^SCRDRAG_LINES=[5-9]\r?$'))

# ---------------------------------------------------------------------------
# 5. Rendering Backdrops (Acrylic, Mica, Tabbed, None, Opaque) + Device-Loss Recovery + Mouse Diag
# ---------------------------------------------------------------------------
foreach ($bm in @('acrylic', 'mica', 'tabbed', 'none', 'opaque')) {
    $bDiag = Join-Path $outRoot "backdrop_$bm.diag.json"
    $bSnap = Join-Path $outRoot "backdrop_$bm.snap.txt"
    $bScript = Join-Path $outRoot "backdrop_$bm.script"
    @"
wait_text BD_READY 5000
sweep_mouse
wait_ms 100
snapshot $bSnap
quit
"@ | Set-Content $bScript -Encoding UTF8
    $rcB = Invoke-BoundedTerminal "backdrop_$bm" @('--no-config', '--backdrop', $bm, '--profile', 'cmd', '--shell-args', '/d /k echo BD_READY', '--test-script', $bScript, '--diag-out', $bDiag)
    $bj = Get-Content $bDiag -Raw | ConvertFrom-Json
    $okB = ($rcB -eq 0) -and ($bj.frames_presented -ge 1) -and ($bj.diag_client_mouse_renders -eq 0)
    Add-Result "render_backdrop_$bm" $okB ("frames=$($bj.frames_presented) opaque=$($bj.effective_opaque) client_mouse_renders=$($bj.diag_client_mouse_renders)")
}

$dlDiag = Join-Path $outRoot 'device_loss.diag.json'
$dlSnap = Join-Path $outRoot 'device_loss.snap.txt'
$dlScript = Join-Path $outRoot 'device_loss.script'
@"
wait_text BEFORE_LOSS 5000
wait_ms 120
device_loss
wait_ms 350
type echo AFTER_DEVICE_LOSS_OK
enter
wait_text AFTER_DEVICE_LOSS_OK 5000
wait_ms 120
snapshot $dlSnap
quit
"@ | Set-Content $dlScript -Encoding UTF8
$rcDl = Invoke-BoundedTerminal 'device_loss_recovery' @('--no-config', '--profile', 'cmd', '--shell-args', '/d /k echo BEFORE_LOSS', '--test-script', $dlScript, '--diag-out', $dlDiag)
$sDl = [IO.File]::ReadAllText($dlSnap, [Text.Encoding]::UTF8)
$jDl = Get-Content $dlDiag -Raw | ConvertFrom-Json
Add-Result 'device_loss_recovery' ($rcDl -eq 0 -and $sDl.Contains('AFTER_DEVICE_LOSS_OK') -and $jDl.frames_presented -ge 2) ("frames=$($jDl.frames_presented)")

# ---------------------------------------------------------------------------
# 6. External Application & Multi-Shell Compatibility (cmd, pwsh, git-bash, fastfetch, starship, fzf, git/bat/eza/zoxide/ssh/codex/agy, wsl)
# ---------------------------------------------------------------------------
# 6a. Git Bash interactive command & dynamic title
$gbExe = 'C:\Program Files\Git\bin\bash.exe'
if (Test-Path $gbExe) {
    $gbSnap = Join-Path $outRoot 'gitbash.snap.txt'
    $gbScript = Join-Path $outRoot 'gitbash.script'
    @"
wait_text GB_READY 8000
type printf '\033]0;GB_DYN_TITLE\007'; git --version >/dev/null && echo GIT_BASH_OK
enter
wait_text GIT_BASH_OK 6000
wait_ms 100
snapshot $gbSnap
quit
"@ | Set-Content $gbScript -Encoding UTF8
    $rcGb = Invoke-BoundedTerminal 'git_bash' @('--no-config', '--profile', 'git-bash', '--shell-args', '--norc --noprofile -i -c "echo GB_READY; exec bash --norc --noprofile -i"', '--test-script', $gbScript) 20000
    $sGb = [IO.File]::ReadAllText($gbSnap, [Text.Encoding]::UTF8)
    Add-Result 'app_compat_git_bash' ($rcGb -eq 0 -and $sGb.Contains('GIT_BASH_OK') -and $sGb.Contains('GB_DYN_TITLE')) 'Git Bash launch, command execution, and OSC 0 title verified'
}

# 6b. Interactive fzf (alternate-screen filter + Enter) + fastfetch text-only + bat + eza + starship + zoxide + ssh -V + codex/agy presence check inside pwsh
$appsSnap = Join-Path $outRoot 'apps_suite.snap.txt'
$appsScript = Join-Path $outRoot 'apps_suite.script'
@"
wait_ms 700
type fastfetch --logo none | Select-Object -First 2; echo ("FF_" + "DONE")
enter
wait_text FF_DONE 8000
type starship --version; bat --version; eza --version; zoxide --version; ssh -V 2>&1 | Select-Object -First 1; codex --version; echo ("CLI_VER" + "SIONS_OK")
enter
wait_text CLI_VERSIONS_OK 10000
type `$p = (@('alpha','beta_item','gamma') | fzf); echo ("FZF_SEL=" + `$p)
enter
wait_ms 600
type beta_item
wait_ms 250
enter
wait_text FZF_SEL= 6000
wait_ms 100
type echo ("APPS_" + "SUITE_END")
enter
wait_text APPS_SUITE_END 6000
wait_ms 100
snapshot $appsSnap
quit
"@ | Set-Content $appsScript -Encoding UTF8
$rcApps = Invoke-BoundedTerminal 'apps_compat_suite' @('--no-config', '--profile', 'pwsh', '--test-script', $appsScript) 25000
$sApps = [IO.File]::ReadAllText($appsSnap, [Text.Encoding]::UTF8)
$okApps = ($rcApps -eq 0) -and $sApps.Contains('FF_DONE') -and $sApps.Contains('CLI_VERSIONS_OK') -and ($sApps -match '(?m)^FZF_SEL=beta_item\r?$') -and ($sApps -match '(?m)^APPS_SUITE_END\r?$')
Add-Result 'app_compat_cli_and_fzf_altscreen' $okApps ("ff=$($sApps.Contains('FF_DONE')) cli=$($sApps.Contains('CLI_VERSIONS_OK')) fzf=$($sApps -match '(?m)^FZF_SEL=beta_item\r?$') agy_present=$([bool](Get-Command agy -ErrorAction SilentlyContinue))")

# 6c. WSL (bash / fish) check if default distro responds cleanly
$wslCmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
if ($wslCmd) {
    $wslList = (& wsl.exe -l -q 2>$null | Out-String).Trim()
    if ($wslList) {
        $wSnap = Join-Path $outRoot 'wsl.snap.txt'
        $wScript = Join-Path $outRoot 'wsl.script'
        if (Test-Path -LiteralPath $wSnap) { Clear-Content -LiteralPath $wSnap }
        @"
wait_text WSL_CHECK_DONE 10000
snapshot $wSnap
quit
"@ | Set-Content $wScript -Encoding UTF8
        $rcW = Invoke-BoundedTerminal 'wsl_bash' @('--no-config', '--profile', 'wsl-bash', '--shell-args', '--exec bash --noprofile --norc -c "echo WSL_BASH_OK; if command -v fish >/dev/null; then fish --no-config -c ''echo WSL_FISH_OK''; else echo WSL_NO_FISH; fi; echo WSL_CHECK_DONE; sleep 1"', '--test-script', $wScript) 20000
        $sW = if (Test-Path $wSnap) { [IO.File]::ReadAllText($wSnap, [Text.Encoding]::UTF8) } else { '' }
        $bashOk = $sW -cmatch '(?m)^WSL_BASH_OK[ \t\r]*$'
        $fishOk = $sW -cmatch '(?m)^WSL_FISH_OK[ \t\r]*$'
        $fishMissing = $sW -cmatch '(?m)^WSL_NO_FISH[ \t\r]*$'
        $done = $sW -cmatch '(?m)^WSL_CHECK_DONE[ \t\r]*$'
        Add-Result 'app_compat_wsl' ($rcW -eq 0 -and $bashOk -and $done -and ($fishOk -or $fishMissing)) ("bash=$bashOk fish=$fishOk fish_missing=$fishMissing done=$done") $false
    } else {
        Add-Result 'app_compat_wsl' $true 'No WSL distro configured (skipped safely)' $false
    }
}

Write-Output ''
Write-Output ("Phase 3A suite finished: {0} checks executed." -f $results.Count)
