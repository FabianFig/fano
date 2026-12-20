param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/phase4a-tests'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repoRoot

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
New-Item -ItemType Directory -Force $OutDir | Out-Null
$outRoot = (Resolve-Path $OutDir).Path

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_.Replace('"', '\"')) + '"' }
        elseif ($_ -eq '') { '""' }
        else { $_ }
    }) -join ' '
}

function Stop-ProcessTree([int]$RootPid) {
    try { & taskkill.exe /PID $RootPid /T /F 2>$null | Out-Null } catch {}
    try { Stop-Process -Id $RootPid -Force -ErrorAction SilentlyContinue } catch {}
}

function Invoke-BoundedTerminal([string]$Name, [string[]]$ArgList, [int]$TimeoutMs = 25000) {
    $argStr = Format-WinArgs $ArgList
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit($TimeoutMs)) {
        Stop-ProcessTree $proc.Id
        throw "[$Name] Timed out after ${TimeoutMs}ms"
    }
    return $proc.ExitCode
}

function Read-Utf8([string]$Path) {
    return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
}

function Get-TabBlock([string]$Layout, [int]$TabIndex) {
    $sb = [System.Text.StringBuilder]::new()
    $inBlock = $false
    foreach ($line in ($Layout -split "`r?`n")) {
        if ($line -match '^TAB\[(\d+)\]') {
            if ([int]$Matches[1] -eq $TabIndex) { $inBlock = $true; [void]$sb.AppendLine($line) }
            elseif ($inBlock) { break }
        } elseif ($inBlock -and $line -match '^\s+PANE\[') {
            [void]$sb.AppendLine($line)
        }
    }
    return $sb.ToString()
}

function Get-LayoutPanes([string]$Layout) {
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($line in ($Layout -split "`r?`n")) {
        if ($line -match '^\s+PANE\[(\d+)\]\s+id=(\d+)\s+sid=(\d+)\s+prof=(\S+)\s+grid=(\d+)x(\d+)\s+rect=(-?\d+),(-?\d+),(-?\d+),(-?\d+)\s+unread=(true|false)\s+exited=(true|false)\s+failed=(true|false)(?:\s+mods=0x([0-9a-fA-F]+))?') {
            $list.Add([PSCustomObject]@{
                Index = [int]$Matches[1]; Id = [int]$Matches[2]; Sid = [int]$Matches[3]
                GridW = [int]$Matches[5]; GridH = [int]$Matches[6]
                X = [int]$Matches[7]; Y = [int]$Matches[8]; W = [int]$Matches[9]; H = [int]$Matches[10]
                Unread = ($Matches[11] -eq 'true'); Exited = ($Matches[12] -eq 'true'); Failed = ($Matches[13] -eq 'true')
                Mods = if ($Matches[14]) { [Convert]::ToInt64($Matches[14], 16) } else { 0 }
            })
        }
    }
    return $list
}

function Test-LayoutGeometry([string]$Layout, [ref]$Detail) {
    $hdr = [regex]::Match($Layout, 'TABS=(\d+) SESSIONS=(\d+).*WIN_W=(\d+) WIN_H=(\d+)')
    if (-not $hdr.Success) { $Detail.Value = 'missing header'; return $false }
    $winW = [int]$hdr.Groups[3].Value
    $winH = [int]$hdr.Groups[4].Value
    $panes = Get-LayoutPanes $Layout
    if ($panes.Count -eq 0) { $Detail.Value = 'no panes parsed'; return $false }
    foreach ($p in $panes) {
        if ($p.GridW -lt 4 -or $p.GridH -lt 2) { $Detail.Value = "pane[$($p.Index)] grid $($p.GridW)x$($p.GridH)"; return $false }
        if ($p.X -lt 0 -or $p.Y -lt 0 -or $p.W -lt 0 -or $p.H -lt 0) { $Detail.Value = "pane[$($p.Index)] negative rect"; return $false }
        if (($p.X + $p.W) -gt $winW -or ($p.Y + $p.H) -gt $winH) { $Detail.Value = "pane[$($p.Index)] rect outside window ${winW}x${winH}"; return $false }
    }
    $Detail.Value = "panes=$($panes.Count) window=${winW}x${winH}"
    return $true
}

function Get-NewProcessIds([string[]]$Names) {
    $set = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($n in $Names) {
        foreach ($p in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) { [void]$set.Add([int]$p.Id) }
    }
    return $set
}

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string]$Name, [bool]$Passed, [string]$Detail) {
    $results.Add([PSCustomObject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Output ("[{0}] {1}: {2}" -f $tag, $Name, $Detail)
    if (-not $Passed) {
        throw "Phase 4A check failed: $Name ($Detail)"
    }
}

# 1. Tabs: multi-profile isolation, background output, unread indicator + identity + cleared on select,
#    direct select (both action and tab-strip mouse click), rename, close.
$snapTab1 = Join-Path $outRoot 'tab_1.snap.txt'
$snapTab2 = Join-Path $outRoot 'tab_2.snap.txt'
$snapTab3 = Join-Path $outRoot 'tab_3.snap.txt'
$layoutTabs = Join-Path $outRoot 'tabs.layout.txt'
$layoutTab2 = Join-Path $outRoot 'tabs_tab2.layout.txt'
$layoutTab3 = Join-Path $outRoot 'tabs_tab3.layout.txt'
$layoutClosed = Join-Path $outRoot 'tabs_closed.layout.txt'
$diagTabs = Join-Path $outRoot 'tabs.diag.json'
$scTabs = Join-Path $outRoot 'tabs.script'
@"
wait_ms 450
type set "MK=TAB1_"
enter
type echo %MK%INIT
enter
wait_text_strict TAB1_INIT 6000
type set "MK=TAB1_SB"
enter
type for /l %i in (1,1,30) do @echo %MK%_%i
enter
wait_text_strict TAB1_SB_30 6000
new_tab_profile pwsh
wait_ms 450
type Write-Output ("TAB2_" + "PWSH_MARK")
enter
wait_text_strict TAB2_PWSH_MARK 10000
rename_tab BuildEnv
wait_ms 100
new_tab_profile cmd
wait_ms 450
type powershell -NoProfile -Command "Start-Sleep -Milliseconds 400; Write-Host ('BG_UNREAD_' + 'PING2')"
enter
wait_ms 80
exec_action select_tab_1
wait_tab_text_strict 2 BG_UNREAD_PING2 12000
wait_ms 120
snapshot_layout $layoutTabs
snapshot $snapTab1
click_tab 1
wait_ms 150
snapshot_layout $layoutTab2
snapshot $snapTab2
exec_action select_tab_3
wait_ms 150
snapshot_layout $layoutTab3
snapshot $snapTab3
exec_action close_tab
wait_ms 150
snapshot_layout $layoutClosed
quit
"@ | Set-Content $scTabs -Encoding UTF8

$rcTabs = Invoke-BoundedTerminal 'tabs_isolation_and_unread' @('--no-config', '--profile', 'cmd', '--tab-visibility', 'auto', '--test-script', $scTabs, '--diag-out', $diagTabs) 32000
$txtT1 = Read-Utf8 $snapTab1
$txtT2 = Read-Utf8 $snapTab2
$txtT3 = Read-Utf8 $snapTab3
$txtLTabs = Read-Utf8 $layoutTabs
$txtLTab2 = Read-Utf8 $layoutTab2
$txtLTab3 = Read-Utf8 $layoutTab3
$txtLClosed = Read-Utf8 $layoutClosed
$blkTab1 = Get-TabBlock $txtLTabs 0
$blkTab2 = Get-TabBlock $txtLTabs 1
$blkTab3 = Get-TabBlock $txtLTabs 2
$blkTab2AfterSel = Get-TabBlock $txtLTab2 2
$blkTab3AfterSel = Get-TabBlock $txtLTab3 2
$panesTab3 = @(Get-LayoutPanes $blkTab3)
$panesTab3After = @(Get-LayoutPanes $blkTab3AfterSel)
$okTabs = ($rcTabs -eq 0) -and
    $txtLTabs.Contains('TABS=3 SESSIONS=3') -and
    $txtLTabs.Contains('TAB_STRIP_VISIBLE=true') -and
    $blkTab2.Contains('title=BuildEnv') -and
    $blkTab1.Contains('unread=false') -and
    ($blkTab3.Contains('unread=true')) -and
    ($blkTab3.Contains('activity=active') -or $blkTab3.Contains('activity=unread')) -and
    $txtT1.Contains('TAB1_INIT') -and $txtT1.Contains('TAB1_SB_1') -and $txtT1.Contains('TAB1_SB_30') -and
    (-not $txtT1.Contains('TAB2_PWSH_MARK')) -and (-not $txtT1.Contains('BG_UNREAD_PING2')) -and
    $txtT2.Contains('TAB2_PWSH_MARK') -and (-not $txtT2.Contains('TAB1_SB_30')) -and (-not $txtT2.Contains('BG_UNREAD_PING2')) -and
    $blkTab2AfterSel.Contains('unread=true') -and
    $panesTab3.Count -gt 0 -and ($panesTab3[0].Unread -eq $true) -and
    $blkTab3AfterSel.Contains('unread=false') -and
    ($panesTab3After.Count -gt 0 -and $panesTab3After[0].Unread -eq $false) -and
    $txtLTab2.Contains('ACTIVE_TAB_ID=2') -and
    $txtLTab3.Contains('ACTIVE_TAB_ID=3') -and
    $txtT3.Contains('BG_UNREAD_PING2') -and
    $txtLClosed.Contains('TABS=2 SESSIONS=2')
$tabDetail = "rc=$rcTabs unread=$($blkTab3.Contains('unread=true')) title2=$($blkTab2.Contains('title=BuildEnv'))"
Add-Result 'tabs_isolation_rename_unread_close' $okTabs $tabDetail

# 2. Nested split panes: horizontal/vertical, splitter drag, click focus, directional focus,
#    maximize/restore, tiny resize geometry, independent pane snapshot, close pane.
$layoutPanes0 = Join-Path $outRoot 'panes_0.layout.txt'
$layoutPanesDrag = Join-Path $outRoot 'panes_drag.layout.txt'
$layoutPanesMax = Join-Path $outRoot 'panes_max.layout.txt'
$layoutPanesTiny = Join-Path $outRoot 'panes_tiny.layout.txt'
$layoutPanesRec = Join-Path $outRoot 'panes_rec.layout.txt'
$snapPane1 = Join-Path $outRoot 'pane_1.snap.txt'
$diagPanes = Join-Path $outRoot 'panes.diag.json'
$scPanes = Join-Path $outRoot 'panes.script'
@"
wait_ms 450
type set "MK=PANE_"
enter
type echo %MK%LEFT_ID
enter
wait_text_strict PANE_LEFT_ID 5000
exec_action split_vertical
wait_ms 450
type set "MK=PANE_"
enter
type echo %MK%TOP_RIGHT
enter
wait_text_strict PANE_TOP_RIGHT 5000
exec_action split_horizontal
wait_ms 450
type set "MK=PANE_"
enter
type echo %MK%BOT_RIGHT
enter
wait_text_strict PANE_BOT_RIGHT 5000
wait_ms 100
snapshot_layout $layoutPanes0
drag_splitter 0 120 0
wait_ms 150
snapshot_layout $layoutPanesDrag
exec_action focus_pane_up
wait_ms 100
type set "MK=FOCUS_"
enter
type echo %MK%HIT_TOP_RIGHT
enter
wait_text_strict FOCUS_HIT_TOP_RIGHT 5000
exec_action focus_pane_left
wait_ms 100
exec_action toggle_pane_maximize
wait_ms 150
snapshot_layout $layoutPanesMax
snapshot $snapPane1
exec_action toggle_pane_maximize
wait_ms 150
resize 240 160
wait_ms 200
snapshot_layout $layoutPanesTiny
resize 1080 660
wait_ms 200
exec_action focus_pane_right
exec_action focus_pane_down
wait_ms 80
exec_action close_pane
wait_ms 200
snapshot_layout $layoutPanesRec
quit
"@ | Set-Content $scPanes -Encoding UTF8

$rcPanes = Invoke-BoundedTerminal 'nested_splits_and_resize' @('--no-config', '--profile', 'cmd', '--test-script', $scPanes, '--diag-out', $diagPanes) 30000
$lp0 = Read-Utf8 $layoutPanes0
$lpDrag = Read-Utf8 $layoutPanesDrag
$lpTiny = Read-Utf8 $layoutPanesTiny
$lpMax = Read-Utf8 $layoutPanesMax
$lpRec = Read-Utf8 $layoutPanesRec
$sp1 = Read-Utf8 $snapPane1
$panes0 = @(Get-LayoutPanes $lp0)
$panesDrag = @(Get-LayoutPanes $lpDrag)
$panesTiny = @(Get-LayoutPanes $lpTiny)
$panesRec = @(Get-LayoutPanes $lpRec)
$w0 = if ($panes0.Count -gt 0) { $panes0[0].W } else { 0 }
$wDrag = if ($panesDrag.Count -gt 0) { $panesDrag[0].W } else { 0 }
$geoDetail = ''
$geoPanes0 = Test-LayoutGeometry $lp0 ([ref]$geoDetail)
$geoPanesTiny = Test-LayoutGeometry $lpTiny ([ref]$geoDetail)
$maxHeader = [regex]::Match($lpMax, 'TABS=\d+ SESSIONS=\d+ ACTIVE_TAB_ID=\d+.*')
$maxPaneId = [regex]::Match((($lpMax -split "`r?`n")[1]), 'active_pane=(\d+) max_pane=(\d+)')
$maxActive = [int]$maxPaneId.Groups[1].Value
$maxMax = [int]$maxPaneId.Groups[2].Value
$okPanes = ($rcPanes -eq 0) -and
    $lp0.Contains('panes=3') -and ($panes0.Count -eq 3) -and $geoPanes0 -and
    ($wDrag -gt $w0) -and ($panesDrag.Count -eq 3) -and
    ($maxActive -eq $maxMax) -and ($maxMax -ne 0) -and
    $sp1.Contains('PANE_LEFT_ID') -and (-not $sp1.Contains('PANE_BOT_RIGHT')) -and (-not $sp1.Contains('FOCUS_HIT_TOP_RIGHT')) -and
    $lpTiny.Contains('panes=3') -and ($panesTiny.Count -eq 3) -and $geoPanesTiny -and
    $lpRec.Contains('panes=2') -and ($panesRec.Count -eq 2) -and $lpRec.Contains('max_pane=null') -and
    $lpRec.Contains('TABS=1 SESSIONS=2')
Add-Result 'nested_splits_drag_max_tiny_close' $okPanes ("rc=$rcPanes pane0_w:$w0->$wDrag max_pane=$maxMax geo=$geoDetail")

# 3. Chrome coherence: single-tab auto hidden strip, focus_mode + fullscreen independence,
#    and decorations=none (titlebar hidden, titlebar tab placement falls back to top).
$layoutSingle = Join-Path $outRoot 'ch_single.layout.txt'
$layoutCh0 = Join-Path $outRoot 'ch_0.layout.txt'
$layoutChFocus = Join-Path $outRoot 'ch_focus.layout.txt'
$layoutChFs = Join-Path $outRoot 'ch_fs.layout.txt'
$layoutChRestored = Join-Path $outRoot 'ch_restored.layout.txt'
$layoutChToggleHidden = Join-Path $outRoot 'ch_toggle_hidden.layout.txt'
$layoutChToggleShown = Join-Path $outRoot 'ch_toggle_shown.layout.txt'
$layoutDecorNone = Join-Path $outRoot 'ch_decor_none.layout.txt'
$scChrome = Join-Path $outRoot 'chrome.script'
@"
wait_ms 500
snapshot_layout $layoutSingle
exec_action new_tab
wait_ms 450
snapshot_layout $layoutCh0
exec_action toggle_focus_mode
wait_ms 150
snapshot_layout $layoutChFocus
exec_action toggle_fullscreen
wait_ms 200
snapshot_layout $layoutChFs
exec_action toggle_fullscreen
exec_action toggle_focus_mode
wait_ms 200
snapshot_layout $layoutChRestored
exec_action toggle_tab_bar
wait_ms 150
snapshot_layout $layoutChToggleHidden
exec_action toggle_tab_bar
wait_ms 150
snapshot_layout $layoutChToggleShown
quit
"@ | Set-Content $scChrome -Encoding UTF8

$rcCh = Invoke-BoundedTerminal 'chrome_focus_fullscreen' @('--no-config', '--profile', 'cmd', '--tab-visibility', 'auto', '--test-script', $scChrome) 20000
$lcS = Read-Utf8 $layoutSingle
$lc0 = Read-Utf8 $layoutCh0
$lcF = Read-Utf8 $layoutChFocus
$lcFs = Read-Utf8 $layoutChFs
$lcR = Read-Utf8 $layoutChRestored
$lcTH = Read-Utf8 $layoutChToggleHidden
$lcTS = Read-Utf8 $layoutChToggleShown
$okCh = ($rcCh -eq 0) -and
    $lcS.Contains('TABS=1 SESSIONS=1') -and $lcS.Contains('TAB_STRIP_VISIBLE=false') -and
    $lcS.Contains('FOCUS_MODE=false') -and $lcS.Contains('FULLSCREEN=false') -and $lcS.Contains('TITLEBAR_VISIBLE=true') -and
    $lc0.Contains('TAB_STRIP_VISIBLE=true') -and $lc0.Contains('FOCUS_MODE=false') -and $lc0.Contains('FULLSCREEN=false') -and
    $lcF.Contains('TAB_STRIP_VISIBLE=false') -and $lcF.Contains('FOCUS_MODE=true') -and $lcF.Contains('TITLEBAR_VISIBLE=false') -and
    $lcF.Contains('EFFECTIVE_TAB_PLACEMENT=top') -and
    $lcFs.Contains('FULLSCREEN=true') -and $lcFs.Contains('FOCUS_MODE=true') -and
    $lcR.Contains('FULLSCREEN=false') -and $lcR.Contains('FOCUS_MODE=false') -and $lcR.Contains('TAB_STRIP_VISIBLE=true') -and
    $lcR.Contains('TABS=2') -and $lcR.Contains('TITLEBAR_VISIBLE=true') -and
    $lcR.Contains('EFFECTIVE_TAB_PLACEMENT=titlebar') -and
    $lcTH.Contains('TABS=2') -and $lcTH.Contains('TAB_STRIP_VISIBLE=false') -and $lcTH.Contains('TITLEBAR_VISIBLE=true') -and
    $lcTS.Contains('TABS=2') -and $lcTS.Contains('TAB_STRIP_VISIBLE=true') -and $lcTS.Contains('TITLEBAR_VISIBLE=true')
Add-Result 'focus_mode_and_fullscreen_independence' $okCh ("rc=$rcCh single_strip_hidden=$($lcS.Contains('TAB_STRIP_VISIBLE=false'))")

$scDecor = Join-Path $outRoot 'decor_none.script'
@"
wait_ms 450
snapshot_layout $layoutDecorNone
quit
"@ | Set-Content $scDecor -Encoding UTF8
$rcDecor = Invoke-BoundedTerminal 'decorations_none_layout' @('--no-config', '--profile', 'cmd', '--decorations', 'none', '--tab-visibility', 'always', '--tab-placement', 'titlebar', '--test-script', $scDecor) 15000
$lcD = Read-Utf8 $layoutDecorNone
$okDecor = ($rcDecor -eq 0) -and
    $lcD.Contains('DECORATIONS=none') -and $lcD.Contains('TITLEBAR_VISIBLE=false') -and
    $lcD.Contains('EFFECTIVE_TAB_PLACEMENT=top') -and $lcD.Contains('TAB_STRIP_VISIBLE=true') -and
    $lcD.Contains('TAB_PLACEMENT=titlebar')
Add-Result 'decorations_none_tab_placement_fallback' $okDecor ("rc=$rcDecor")

# 4. Session duplication: explicit OSC 7 local CWD and initial configured CWD; no command replay/process clone.
$dupBaseDir = Join-Path $outRoot 'DupBaseDir'
$dupDir = Join-Path $outRoot 'DupTargetDir'
$dupNoDir = Join-Path $outRoot 'DupNoOscDir'
foreach ($d in @($dupBaseDir, $dupDir, $dupNoDir)) { New-Item -ItemType Directory -Force $d | Out-Null }
$dupUri = 'file:///' + ($dupDir.Replace('\', '/'))
$snapDup = Join-Path $outRoot 'dup_sess.snap.txt'
$layoutDup = Join-Path $outRoot 'dup.layout.txt'
$scDup = Join-Path $outRoot 'dup.script'
@"
wait_ms 450
type pwsh -NoProfile -Command "[Console]::Write([char]27 + ']7;$dupUri' + [char]7 + 'OSC7_' + 'ARMED' + [Environment]::NewLine)"
enter
wait_text_strict OSC7_ARMED 9000
exec_action duplicate_session
wait_ms 600
type cd
enter
wait_text_strict DupTargetDir 5000
snapshot_layout $layoutDup
snapshot $snapDup
quit
"@ | Set-Content $scDup -Encoding UTF8

$rcDup = Invoke-BoundedTerminal 'session_duplication_osc7' @('--no-config', '--profile', 'cmd', '--cwd', $dupBaseDir, '--test-script', $scDup) 22000
$txtDup = Read-Utf8 $snapDup
$txtLDup = Read-Utf8 $layoutDup
$okDup = ($rcDup -eq 0) -and
    $txtDup.Contains('DupTargetDir') -and (-not $txtDup.Contains('OSC7_ARMED')) -and
    (-not $txtDup.Contains('DupBaseDir')) -and
    $txtLDup.Contains('TABS=2 SESSIONS=2')
Add-Result 'session_duplication_cwd_without_replay' $okDup ("rc=$rcDup")

$snapDupNoOsc = Join-Path $outRoot 'dup_no_osc.snap.txt'
$layoutDupNoOsc = Join-Path $outRoot 'dup_no_osc.layout.txt'
$scDupNoOsc = Join-Path $outRoot 'dup_no_osc.script'
@"
wait_ms 450
type set "MK=SRC_"
enter
type echo %MK%TOKEN_ALPHA
enter
wait_text_strict SRC_TOKEN_ALPHA 6000
exec_action duplicate_session
wait_ms 600
type cd
enter
wait_text_strict DupNoOscDir 5000
snapshot_layout $layoutDupNoOsc
snapshot $snapDupNoOsc
quit
"@ | Set-Content $scDupNoOsc -Encoding UTF8
$rcDupNoOsc = Invoke-BoundedTerminal 'session_duplication_initial_cwd' @('--no-config', '--profile', 'cmd', '--cwd', $dupNoDir, '--test-script', $scDupNoOsc) 22000
$txtDupNoOsc = Read-Utf8 $snapDupNoOsc
$txtLDupNoOsc = Read-Utf8 $layoutDupNoOsc
$okDupNoOsc = ($rcDupNoOsc -eq 0) -and
    $txtDupNoOsc.Contains('DupNoOscDir') -and (-not $txtDupNoOsc.Contains('SRC_TOKEN_ALPHA')) -and
    $txtLDupNoOsc.Contains('TABS=2 SESSIONS=2')
Add-Result 'session_duplication_initial_cwd_without_replay' $okDupNoOsc ("rc=$rcDupNoOsc")

# 5. Concurrent background flood + live reload of tabs/panes/sessions presentation & limits
#    + device loss recovery + post-close single-tab strip visibility.
$snapFloodFg = Join-Path $outRoot 'flood_fg.snap.txt'
$snapFloodBg = Join-Path $outRoot 'flood_bg.snap.txt'
$snapFloodSingle = Join-Path $outRoot 'flood_single.snap.txt'
$layoutConcInitial = Join-Path $outRoot 'conc_initial.layout.txt'
$layoutConcReload = Join-Path $outRoot 'conc_reload.layout.txt'
$layoutConcLimited = Join-Path $outRoot 'conc_limited.layout.txt'
$layoutConcAfterClose = Join-Path $outRoot 'conc_after_close.layout.txt'
$diagConc = Join-Path $outRoot 'concurrent.diag.json'
$relCfg = Join-Path $outRoot 'multi_reload.toml'
$relAlt = Join-Path $outRoot 'multi_reload_alt.toml'
@"
default_profile = "cmd"
[font]
family = "Cascadia Code"
size = 11.0
[tabs]
visibility = "auto"
placement = "titlebar"
"@ | Set-Content $relCfg -Encoding UTF8
@"
default_profile = "cmd"
[font]
family = "Cascadia Code"
size = 11.0
[tabs]
visibility = "always"
placement = "bottom"
strip_height = 30
tab_max_width = 240
show_activity_indicators = true
show_unread_indicator = true
[panes]
min_cols = 16
min_rows = 6
splitter_width = 3
inactive_dim = 0.30
[sessions]
max_sessions = 2
max_tabs = 2
max_panes_per_tab = 1
confirm_close_busy = false
activity_cooldown_ms = 500
"@ | Set-Content $relAlt -Encoding UTF8

$scConc = Join-Path $outRoot 'concurrent.script'
@"
wait_ms 450
exec_action new_tab
wait_ms 500
snapshot_layout $layoutConcInitial
rename_tab BG_Flood
type set "MK=BG_"
enter
type for /l %i in (1,1,400) do @echo %MK%FLOOD_ROW_%i
enter
click_tab 0
wait_ms 100
rename_tab FG_Active
type set "MK=FG_"
enter
type echo %MK%READY_BEFORE_RELOAD
enter
wait_text_strict FG_READY_BEFORE_RELOAD 6000
type set "MK=CP_"
enter
type copy /y "$relAlt" "$relCfg" >nul && echo %MK%COPIED
enter
wait_text_strict CP_COPIED 5000
exec_action reload_config
wait_ms 150
snapshot_layout $layoutConcReload
exec_action new_tab
exec_action split_vertical
wait_ms 120
snapshot_layout $layoutConcLimited
device_loss
wait_ms 350
type set "MK=FG_"
enter
type echo %MK%ALIVE_AFTER_DEVLOSS
enter
wait_text_strict FG_ALIVE_AFTER_DEVLOSS 6000
snapshot $snapFloodFg
exec_action select_tab_2
wait_tab_text_strict 1 BG_FLOOD_ROW_400 12000
type set "MK=BG_"
enter
type echo %MK%DONE_MARKER
enter
wait_text_strict BG_DONE_MARKER 6000
snapshot $snapFloodBg
exec_action close_tab
wait_ms 200
snapshot_layout $layoutConcAfterClose
snapshot $snapFloodSingle
quit
"@ | Set-Content $scConc -Encoding UTF8

$rcConc = Invoke-BoundedTerminal 'concurrent_flood_reload_devloss' @('--config', $relCfg, '--profile', 'cmd', '--test-script', $scConc, '--diag-out', $diagConc) 35000
$jConc = Get-Content $diagConc -Raw | ConvertFrom-Json
$sFg = Read-Utf8 $snapFloodFg
$sBg = Read-Utf8 $snapFloodBg
$sSingle = Read-Utf8 $snapFloodSingle
$lConcInit = Read-Utf8 $layoutConcInitial
$lConcReload = Read-Utf8 $layoutConcReload
$lConcLimited = Read-Utf8 $layoutConcLimited
$lConcAfter = Read-Utf8 $layoutConcAfterClose
$rectInit = [regex]::Match((Get-TabBlock $lConcInit 0), 'rect=(-?\d+),(-?\d+),(\d+),(\d+)')
$rectReload = [regex]::Match((Get-TabBlock $lConcReload 0), 'rect=(-?\d+),(-?\d+),(\d+),(\d+)')
$gridInit = [regex]::Match((Get-TabBlock $lConcInit 0), 'grid=(\d+)x(\d+)')
$gridReload = [regex]::Match((Get-TabBlock $lConcReload 0), 'grid=(\d+)x(\d+)')
$okConc = ($rcConc -eq 0) -and
    $lConcInit.Contains('TABS=2 SESSIONS=2') -and $lConcInit.Contains('EFFECTIVE_TAB_PLACEMENT=titlebar') -and
    $lConcInit.Contains('TAB_STRIP_VISIBLE=true') -and
    $lConcReload.Contains('EFFECTIVE_TAB_PLACEMENT=bottom') -and $lConcReload.Contains('TAB_STRIP_VISIBLE=true') -and
    $rectInit.Success -and $rectReload.Success -and $gridInit.Success -and $gridReload.Success -and
    ([int]$rectReload.Groups[3].Value -gt [int]$rectInit.Groups[3].Value) -and
    ([int]$rectReload.Groups[2].Value -gt [int]$rectInit.Groups[2].Value) -and
    ([int]$gridReload.Groups[2].Value -lt [int]$gridInit.Groups[2].Value) -and
    $lConcLimited.Contains('TABS=2 SESSIONS=2') -and
    (Get-TabBlock $lConcLimited 0).Contains('panes=1') -and
    (Get-TabBlock $lConcLimited 1).Contains('panes=1') -and
    $sFg.Contains('FG_ALIVE_AFTER_DEVLOSS') -and (-not $sFg.Contains('BG_FLOOD_ROW_400')) -and
    $sBg.Contains('BG_FLOOD_ROW_400') -and $sBg.Contains('BG_DONE_MARKER') -and
    $lConcAfter.Contains('TABS=1 SESSIONS=1') -and $lConcAfter.Contains('TAB_STRIP_VISIBLE=true') -and
    $sSingle.Contains('FG_ALIVE_AFTER_DEVLOSS') -and (-not $sSingle.Contains('BG_FLOOD_ROW_400')) -and
    ([int]$jConc.tab_count -eq 1) -and ([int]$jConc.session_count -eq 1)
Add-Result 'concurrent_flood_reload_and_devloss' $okConc ("rc=$rcConc tabs=$($jConc.tab_count) sessions=$($jConc.session_count) frames=$($jConc.frames_presented) handles=$($jConc.handle_count)")

# 6. Unavailable profile clear error session handling (no crash; clean pane error state)
$layoutFail = Join-Path $outRoot 'fail_prof.layout.txt'
$snapFail = Join-Path $outRoot 'fail_prof.snap.txt'
$layoutFailClosed = Join-Path $outRoot 'fail_prof_closed.layout.txt'
$scFail = Join-Path $outRoot 'fail_prof.script'
@"
wait_ms 450
new_tab_profile nonexistent-shell-profile-404
wait_ms 250
snapshot_layout $layoutFail
snapshot $snapFail
exec_action close_tab
wait_ms 150
snapshot_layout $layoutFailClosed
quit
"@ | Set-Content $scFail -Encoding UTF8
$rcFail = Invoke-BoundedTerminal 'unavailable_profile_resilience' @('--no-config', '--profile', 'cmd', '--test-script', $scFail) 18000
$lFail = Read-Utf8 $layoutFail
$sFail = Read-Utf8 $snapFail
$lFailClosed = Read-Utf8 $layoutFailClosed
Add-Result 'unavailable_profile_error_state' (($rcFail -eq 0) -and $lFail.Contains('failed=true') -and $lFail.Contains('activity=failed') -and $sFail.Contains('nonexistent-shell-profile-404') -and $sFail.Contains('Unavailable shell profile') -and $lFailClosed.Contains('TABS=1 SESSIONS=1')) ("rc=$rcFail")

# 7. Multi-session open/close churn + descendant process-tree cleanup + orphan check
$beforeNames = @('cmd', 'OpenConsole', 'conhost')
$beforeIds = Get-NewProcessIds $beforeNames
$sentinelReady = Join-Path $outRoot 'sentinel_ready.txt'
$sentinelMarker = "PHASE4A_SENTINEL_" + [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (Test-Path $sentinelReady) { Remove-Item $sentinelReady -Force }
$layoutChurnBefore = Join-Path $outRoot 'churn_before.layout.txt'
$layoutChurnFinal = Join-Path $outRoot 'churn_final.layout.txt'
$scChurn = Join-Path $outRoot 'churn.script'
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('wait_ms 450')
for ($k = 1; $k -le 4; $k++) {
    $lines.Add('exec_action new_tab')
    $lines.Add('wait_ms 140')
    $lines.Add('exec_action split_vertical')
    $lines.Add('wait_ms 140')
    $lines.Add('exec_action close_tab')
    $lines.Add('wait_ms 100')
}
$lines.Add('exec_action new_tab')
$lines.Add('wait_ms 450')
$sentinelCmd = "start `"`" /b cmd /c `"echo READY>$sentinelReady & ping -n 30 127.0.0.1 >nul & rem $sentinelMarker`""
$lines.Add("type $sentinelCmd")
$lines.Add('enter')
$lines.Add('wait_ms 1000')
$lines.Add("snapshot_layout $layoutChurnBefore")
$lines.Add('exec_action close_tab')
$lines.Add('wait_ms 500')
$lines.Add("snapshot_layout $layoutChurnFinal")
$lines.Add('quit')
$lines | Set-Content $scChurn -Encoding UTF8
$diagChurn = Join-Path $outRoot 'churn.diag.json'
$rcChurn = Invoke-BoundedTerminal 'multi_session_churn' @('--no-config', '--profile', 'cmd', '--test-script', $scChurn, '--diag-out', $diagChurn) 30000
Start-Sleep -Milliseconds 500
$afterIds = Get-NewProcessIds $beforeNames
$newProcs = @($afterIds | Where-Object { -not $beforeIds.Contains($_) })
$sentinelLeft = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($sentinelMarker) })
$sentinelRan = Test-Path $sentinelReady
$lChurnBefore = Read-Utf8 $layoutChurnBefore
$lChurnFinal = Read-Utf8 $layoutChurnFinal
$jChurn = Get-Content $diagChurn -Raw | ConvertFrom-Json
Add-Result 'multi_session_churn_no_orphans' (($rcChurn -eq 0) -and $sentinelRan -and ($sentinelLeft.Count -eq 0) -and ($newProcs.Count -eq 0) -and $lChurnBefore.Contains('TABS=2 SESSIONS=2') -and $lChurnFinal.Contains('TABS=1 SESSIONS=1')) ("rc=$rcChurn sentinel_ran=$sentinelRan sentinel_left=$($sentinelLeft.Count) orphan_procs=$($newProcs.Count) handles=$($jChurn.handle_count)")

# 8. Pane mouse-focus handoff and per-pane input/viewport isolation
$layoutIso0 = Join-Path $outRoot 'iso_0.layout.txt'
$layoutIsoSel = Join-Path $outRoot 'iso_sel.layout.txt'
$layoutIsoLeft = Join-Path $outRoot 'iso_left.layout.txt'
$snapIsoLeft = Join-Path $outRoot 'iso_left.snap.txt'
$scIso = Join-Path $outRoot 'iso.script'
@"
wait_ms 450
type set "MK=LEFT_"
enter
type echo %MK%PANE_TOKEN
enter
wait_text_strict LEFT_PANE_TOKEN 5000
exec_action split_vertical
wait_ms 450
snapshot_layout $layoutIso0
type set "MK=RIGHT_"
enter
type echo %MK%PANE_TOKEN
enter
wait_text_strict RIGHT_PANE_TOKEN 5000
drag 0 1 6 1
wait_ms 80
key_vk a0 2a 0 0 1 1 0
wait_ms 60
snapshot_layout $layoutIsoSel
click_pane 0
wait_ms 120
snapshot_layout $layoutIsoLeft
type set "MK=LEFT_"
enter
type echo %MK%AFTER_CLICK
enter
wait_text_strict LEFT_AFTER_CLICK 5000
snapshot $snapIsoLeft
quit
"@ | Set-Content $scIso -Encoding UTF8
$rcIso = Invoke-BoundedTerminal 'pane_focus_input_isolation' @('--no-config', '--profile', 'cmd', '--test-script', $scIso) 20000
$lIso0 = Read-Utf8 $layoutIso0
$lIsoSel = Read-Utf8 $layoutIsoSel
$lIsoLeft = Read-Utf8 $layoutIsoLeft
$sIsoLeft = Read-Utf8 $snapIsoLeft
$pIso0 = @(Get-LayoutPanes $lIso0)
$pIsoSel = @(Get-LayoutPanes $lIsoSel)
$pIsoLeft = @(Get-LayoutPanes $lIsoLeft)
$hdr0 = [regex]::Match(($lIso0 -split "`r?`n")[0], 'TABS=(\d+) SESSIONS=(\d+) ACTIVE_TAB_ID=(\d+)')
$t0 = Get-TabBlock $lIso0 0
$hdrLeft = [regex]::Match(($lIsoLeft -split "`r?`n")[0], 'TABS=(\d+) SESSIONS=(\d+) ACTIVE_TAB_ID=(\d+)')
$tLeft = Get-TabBlock $lIsoLeft 0
$active0 = [regex]::Match($t0, 'active_pane=(\d+)')
$activeLeft = [regex]::Match($tLeft, 'active_pane=(\d+)')
$pane0Ids = @($pIso0 | ForEach-Object { $_.Id })
$okIso = ($rcIso -eq 0) -and ($pIso0.Count -eq 2) -and
    $active0.Success -and $activeLeft.Success -and
    ([int]$active0.Groups[1].Value -ne [int]$activeLeft.Groups[1].Value) -and
    ($pane0Ids -contains [int]$activeLeft.Groups[1].Value) -and
    $lIsoSel.Contains('SEL_SID=0 SEL_PANE=0') -eq $false -and
    ([int]([regex]::Match($lIsoSel, 'SEL_SID=(\d+)').Groups[1].Value) -gt 0) -and
    $lIsoSel.Contains('mods=0x1') -and
    $lIsoLeft.Contains('SEL_SID=0 SEL_PANE=0') -and
    (-not $lIsoLeft.Contains('mods=0x1')) -and
    ($pIsoLeft | Where-Object { $_.Mods -ne 0 } | Measure-Object).Count -eq 0 -and
    $sIsoLeft.Contains('LEFT_PANE_TOKEN') -and $sIsoLeft.Contains('LEFT_AFTER_CLICK') -and (-not $sIsoLeft.Contains('RIGHT_PANE_TOKEN'))
Add-Result 'pane_focus_input_isolation' $okIso ("rc=$rcIso active:$($active0.Groups[1].Value)->$($activeLeft.Groups[1].Value)")

# 9. Real keyboard shortcut dispatch (via onKeyDown -> matchKeyBinding), AltGr safety,
#    and strict wait failure non-zero exit verification.
$layoutHk = Join-Path $outRoot 'hotkey.layout.txt'
$snapHkTab1 = Join-Path $outRoot 'hotkey_tab1.snap.txt'
$scHk = Join-Path $outRoot 'hotkey.script'
# GHOSTTY_MODS: SHIFT=0x01, CTRL=0x02, ALT=0x04 -> CTRL+SHIFT=0x03, ALT+SHIFT=0x05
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
snapshot_layout $layoutHk
snapshot $snapHkTab1
quit
"@ | Set-Content $scHk -Encoding UTF8
$rcHk = Invoke-BoundedTerminal 'real_hotkey_dispatch_and_altgr' @('--no-config', '--profile', 'cmd', '--test-script', $scHk) 25000
$lHk = Read-Utf8 $layoutHk
$sHk1 = Read-Utf8 $snapHkTab1
$okHk = ($rcHk -eq 0) -and $lHk.Contains('TABS=2 SESSIONS=3 ACTIVE_TAB_ID=1') -and $sHk1.Contains('@MK_ALTGR_LITERAL')
Add-Result 'real_hotkey_dispatch_and_altgr' $okHk ("rc=$rcHk")

# Negative strict wait verification: missing text must fail with non-zero exit code
$scFailWait = Join-Path $outRoot 'strict_fail.script'
@"
wait_ms 200
wait_text_strict __MISSING_SENTINEL_NEVER_EMITTED__ 300
quit
"@ | Set-Content $scFailWait -Encoding UTF8
$rcStrictFail = Invoke-BoundedTerminal 'strict_wait_failure_exit' @('--no-config', '--profile', 'cmd', '--test-script', $scFailWait) 10000
Add-Result 'strict_wait_nonzero_exit' ($rcStrictFail -ne 0) ("exit_code=$rcStrictFail")

# 10. Multi-window independent lifecycle: two concurrent windows run isolated shells & exit cleanly
$snapWinA = Join-Path $outRoot 'win_a.snap.txt'
$snapWinB = Join-Path $outRoot 'win_b.snap.txt'
$scWinA = Join-Path $outRoot 'win_a.script'
$scWinB = Join-Path $outRoot 'win_b.script'
@"
wait_ms 400
type set "MW=WIN_A_"
enter
type echo %MW%ISOLATED
enter
wait_text_strict WIN_A_ISOLATED 6000
snapshot $snapWinA
quit
"@ | Set-Content $scWinA -Encoding UTF8
@"
wait_ms 400
type set "MW=WIN_B_"
enter
type echo %MW%ISOLATED
enter
wait_text_strict WIN_B_ISOLATED 6000
snapshot $snapWinB
quit
"@ | Set-Content $scWinB -Encoding UTF8

$pA = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--test-script', $scWinA)) -WorkingDirectory $binDir -PassThru
$pB = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--test-script', $scWinB)) -WorkingDirectory $binDir -PassThru
$okWaitA = $pA.WaitForExit(20000)
$okWaitB = $pB.WaitForExit(20000)
if (-not $okWaitA) { Stop-ProcessTree $pA.Id }
if (-not $okWaitB) { Stop-ProcessTree $pB.Id }
$sWinA = if (Test-Path $snapWinA) { Read-Utf8 $snapWinA } else { '' }
$sWinB = if (Test-Path $snapWinB) { Read-Utf8 $snapWinB } else { '' }
$okMultiWin = $okWaitA -and $okWaitB -and ($pA.ExitCode -eq 0) -and ($pB.ExitCode -eq 0) -and
    $sWinA.Contains('WIN_A_ISOLATED') -and (-not $sWinA.Contains('WIN_B_ISOLATED')) -and
    $sWinB.Contains('WIN_B_ISOLATED') -and (-not $sWinB.Contains('WIN_A_ISOLATED'))
Add-Result 'multi_window_independent_lifecycle' $okMultiWin ("pids=$($pA.Id),$($pB.Id) rc=$($pA.ExitCode),$($pB.ExitCode)")

Write-Output ''
Write-Output ("Phase 4A suite finished: {0} checks passed." -f $results.Count)
