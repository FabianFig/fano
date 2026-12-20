param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/phase4b-tests',
    [switch]$Hidden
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
    if ($Hidden) { $ArgList += '--test-hidden' }
    $argStr = Format-WinArgs $ArgList
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru -WindowStyle Hidden
    if (-not $proc.WaitForExit($TimeoutMs)) {
        Stop-ProcessTree $proc.Id
        throw "[$Name] Timed out after ${TimeoutMs}ms"
    }
    return $proc.ExitCode
}

$results = [System.Collections.Generic.List[object]]::new()
$allOk = $true

function Record-Check([string]$Name, [bool]$Passed, [string]$Detail) {
    $results.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    if (-not $Passed) { $script:allOk = $false }
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Host ("[{0}] {1}: {2}" -f $tag, $Name, $Detail)
}

function Parse-KV([string]$Text) {
    $ht = @{}
    foreach ($tok in ($Text.Trim() -split '\s+')) {
        if ($tok -match '^([^=]+)=(.*)$') { $ht[$Matches[1]] = $Matches[2] }
    }
    return $ht
}

# 1. Single-session search: CI literal, CS literal, regex toggle, invalid regex syntax error, next/prev nav, Esc close
$cfgSearch = Join-Path $outRoot 'search_cfg.toml'
[IO.File]::WriteAllText($cfgSearch, @"
default_profile = "cmd"
[search]
case_sensitive = false
regex = false
wrap = true
scope = "pane"
"@, [Text.Encoding]::ASCII)

$s1Out1 = Join-Path $outRoot 's1_ci.txt'
$s1Out2 = Join-Path $outRoot 's1_cs.txt'
$s1Out3 = Join-Path $outRoot 's1_nav.txt'
$s1Out4 = Join-Path $outRoot 's1_rx.txt'
$s1Out5 = Join-Path $outRoot 's1_err.txt'
$s1Out6 = Join-Path $outRoot 's1_closed.txt'
$s1Term = Join-Path $outRoot 's1_term.txt'
$s1Script = Join-Path $outRoot 's1_script.txt'
Remove-Item $s1Out1,$s1Out2,$s1Out3,$s1Out4,$s1Out5,$s1Out6,$s1Term -Force -ErrorAction SilentlyContinue

[IO.File]::WriteAllText($s1Script, @"
wait_text_strict > 5000
type set "P4=P4B_"
enter
type echo %P4%Alpha_Token_1 && echo %P4%alpha_token_2 && echo %P4%BETA_99
enter
wait_text_strict P4B_BETA_99 5000
search_open
search_type P4B_Alpha
wait_ms 120
snapshot_search $s1Out1
exec_action toggle_search_case
wait_ms 100
snapshot_search $s1Out2
exec_action toggle_search_case
wait_ms 80
search_next
wait_ms 100
snapshot_search $s1Out3
search_clear
exec_action toggle_search_regex
search_type P4B_[A-Z]+_[0-9]{2}$
wait_ms 120
snapshot_search $s1Out4
search_clear
search_type (unclosed_rx
wait_ms 120
snapshot_search $s1Out5
exec_action close_search
wait_ms 100
snapshot_search $s1Out6
type echo %P4%TERM_INTACT_OK
enter
wait_text_strict P4B_TERM_INTACT_OK 4000
snapshot $s1Term
quit
"@, [Text.Encoding]::ASCII)

$ec1 = Invoke-BoundedTerminal 'search-single' @('--config', $cfgSearch, '--test-script', $s1Script, '--stay-open')
$kv1 = Parse-KV (Get-Content $s1Out1 -Raw)
$kv2 = Parse-KV (Get-Content $s1Out2 -Raw)
$kv3 = Parse-KV (Get-Content $s1Out3 -Raw)
$kv4 = Parse-KV (Get-Content $s1Out4 -Raw)
$kv5 = Parse-KV (Get-Content $s1Out5 -Raw)
$kv6 = Parse-KV (Get-Content $s1Out6 -Raw)
$term1 = Get-Content $s1Term -Raw

$ok1 = ($ec1 -eq 0) -and ($kv1['OPEN'] -eq 'true') -and ([int]$kv1['TOTAL'] -ge 2) -and
       ($kv2['CASE'] -eq 'true') -and ([int]$kv2['TOTAL'] -eq 1) -and
       ([int]$kv3['CURRENT'] -eq 2) -and
       ($kv4['REGEX'] -eq 'true') -and ([int]$kv4['TOTAL'] -eq 1) -and
       ([int]$kv5['TOTAL'] -eq 0) -and ($kv5['ERR'].Length -gt 0) -and
       ($kv6['OPEN'] -eq 'false') -and ($term1 -match 'P4B_TERM_INTACT_OK')

Record-Check 'search_literal_case_regex_err_close_and_focus_return' $ok1 ("ec=$ec1 ci=$($kv1['TOTAL']) cs=$($kv2['TOTAL']) nav=$($kv3['CURRENT']) rx=$($kv4['TOTAL']) err=$($kv5['ERR']) closed=$($kv6['OPEN'])")

# 2. Multi-pane / multi-tab search scope isolation & cross-tab navigation (pane -> tab -> window)
$s2Pane = Join-Path $outRoot 's2_pane.txt'
$s2Tab = Join-Path $outRoot 's2_tab.txt'
$s2Win = Join-Path $outRoot 's2_win.txt'
$s2Jump = Join-Path $outRoot 's2_jump.txt'
$s2Script = Join-Path $outRoot 's2_script.txt'
Remove-Item $s2Pane,$s2Tab,$s2Win,$s2Jump -Force -ErrorAction SilentlyContinue

[IO.File]::WriteAllText($s2Script, @"
wait_text_strict > 5000
type set "MK=MULTI_"
enter
type echo %MK%TARGET_TAB0_P0
enter
wait_text_strict MULTI_TARGET_TAB0_P0 4000
split_v_profile cmd
wait_text_strict > 5000
type set "MK=MULTI_"
enter
type echo %MK%TARGET_TAB0_P1
enter
wait_text_strict MULTI_TARGET_TAB0_P1 4000
new_tab_profile cmd
wait_text_strict > 5000
type set "MK=MULTI_"
enter
type echo %MK%TAB1_ONLY && echo %MK%TARGET_TAB1_P0
enter
wait_text_strict MULTI_TARGET_TAB1_P0 4000
exec_action prev_tab
wait_ms 150
search_open
search_type MULTI_TARGET_
wait_ms 120
snapshot_search $s2Pane
exec_action toggle_search_scope
wait_ms 120
snapshot_search $s2Tab
exec_action toggle_search_scope
wait_ms 120
snapshot_search $s2Win
search_clear
search_type MULTI_TAB1_ONLY
wait_ms 150
snapshot_search $s2Jump
quit
"@, [Text.Encoding]::ASCII)

$ec2 = Invoke-BoundedTerminal 'search-scope' @('--config', $cfgSearch, '--test-script', $s2Script, '--stay-open')
$m1 = Parse-KV (Get-Content $s2Pane -Raw)
$m2 = Parse-KV (Get-Content $s2Tab -Raw)
$m3 = Parse-KV (Get-Content $s2Win -Raw)
$m4 = Parse-KV (Get-Content $s2Jump -Raw)

$ok2 = ($ec2 -eq 0) -and ($m1['SCOPE'] -eq 'pane') -and ([int]$m1['TOTAL'] -eq 1) -and
       ($m2['SCOPE'] -eq 'tab') -and ([int]$m2['TOTAL'] -eq 2) -and
       ($m3['SCOPE'] -eq 'window') -and ([int]$m3['TOTAL'] -eq 3) -and
       ([int]$m4['TOTAL'] -eq 1) -and ($m4['ACTIVE_TAB_ID'] -ne $m1['ACTIVE_TAB_ID'])

Record-Check 'search_scope_pane_tab_window_and_cross_tab_jump' $ok2 ("ec=$ec2 pane=$($m1['TOTAL']) tab=$($m2['TOTAL']) win=$($m3['TOTAL']) jump_tab=$($m4['ACTIVE_TAB_ID'])!=orig=$($m1['ACTIVE_TAB_ID'])")

$reportPath = Join-Path $outRoot 'phase4b_search_results.json'
[IO.File]::WriteAllText($reportPath, ($results | ConvertTo-Json -Depth 4), [Text.Encoding]::ASCII)
if (-not $allOk) { throw 'One or more Phase4B_Search checks failed.' }
Write-Host "Phase4B_Search ALL PASSED -> $reportPath"
