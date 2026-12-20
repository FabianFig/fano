param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/phase4b-tests'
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
    $proc = Start-Process -FilePath $exePath -WorkingDirectory $binDir -ArgumentList $argStr -PassThru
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

function Parse-LineKV([string]$Text) {
    $ht = @{}
    foreach ($ln in ($Text -split "`r?`n")) {
        $idx = $ln.IndexOf('=')
        if ($idx -gt 0) {
            $ht[$ln.Substring(0, $idx)] = $ln.Substring($idx + 1).TrimEnd("`r")
        }
    }
    return $ht
}

# 1. Passive profile & WSL distro CLI probe without modifying personal config or starting stopped distros
$cfgPath = Join-Path $outRoot 'interop_cfg.toml'
[IO.File]::WriteAllText($cfgPath, @"
default_profile = "cmd"
[interoperability]
enabled = true
discover_shells = true
discover_wsl = true
[desktop]
file_drop = true
path_quoting = "auto"
confirm_external_links = true
"@, [Text.Encoding]::ASCII)

$listOut = & $exePath --config $cfgPath --list-profiles 2>&1 | Out-String
$listOk = ($LASTEXITCODE -eq 0) -and ($listOut -match 'Discovered Catalog') -and ($listOut -match 'cmd') -and ($listOut -match 'env=windows')
Record-Check 'cli_list_profiles_discovered_catalog' $listOk ("exit=$LASTEXITCODE has_cmd=$($listOut -match 'cmd')")

# 2. Interactive session: chooser modal, env inspector modal, CWD tracking + cross-env switching in equivalent dir
$workSubdir = Join-Path $outRoot 'Work_Space Dir'
New-Item -ItemType Directory -Force $workSubdir | Out-Null

$snapChooser = Join-Path $outRoot 'interop_chooser.txt'
$snapInsp = Join-Path $outRoot 'interop_inspector.txt'
$snapBefore = Join-Path $outRoot 'interop_before.txt'
$snapAfter = Join-Path $outRoot 'interop_after.txt'
$snapLayout = Join-Path $outRoot 'interop_layout.txt'
$iScript = Join-Path $outRoot 'interop_script.txt'
Remove-Item $snapChooser,$snapInsp,$snapBefore,$snapAfter,$snapLayout -Force -ErrorAction SilentlyContinue

$destTarget = if ($listOut -match 'git-bash') { 'git-bash' } else { 'cmd' }

[IO.File]::WriteAllText($iScript, @"
wait_text_strict > 5000
open_profile_chooser new_tab
wait_ms 100
snapshot_modal $snapChooser
modal_close
wait_ms 80
inspect_env
wait_ms 100
snapshot_modal $snapInsp
modal_close
wait_ms 80
snapshot_interop $snapBefore
switch_profile_cwd $destTarget
wait_ms 600
snapshot_interop $snapAfter
snapshot_layout $snapLayout
quit
"@, [Text.Encoding]::ASCII)

$ec = Invoke-BoundedTerminal 'interop-flow' @('--config', $cfgPath, '--cwd', $workSubdir, '--test-script', $iScript, '--stay-open')
$chTxt = Get-Content $snapChooser -Raw
$inTxt = Get-Content $snapInsp -Raw
$bKv = Parse-LineKV (Get-Content $snapBefore -Raw)
$aKv = Parse-LineKV (Get-Content $snapAfter -Raw)
$layTxt = Get-Content $snapLayout -Raw

$okChooser = ($chTxt -match 'OPEN=true KIND=profile_chooser') -and ($chTxt -match 'ROW\[0\]')
$okInsp = ($inTxt -match 'OPEN=true KIND=env_inspector') -and ($inTxt -match 'Environment:') -and ($inTxt -match 'Windows Path:') -and ($inTxt -match 'WSL Path:')
$okTrans = ($bKv['ENV_KIND'] -eq 'windows') -and ($bKv['TR_WIN'] -eq $workSubdir) -and
           ($bKv['TR_WSL'] -match '^/mnt/[a-z]/.*Work_Space Dir$') -and ($bKv['TR_POSIX'] -match '^/[a-z]/.*Work_Space Dir$')
$okSwitch = ($ec -eq 0) -and ($layTxt -match 'TABS=2 SESSIONS=2') -and ($aKv['CWD'] -ne '')

Record-Check 'profile_chooser_modal_and_items' $okChooser ($chTxt -replace "`r?`n", ' | ')
Record-Check 'env_inspector_modal_non_sensitive' $okInsp ($inTxt -replace "`r?`n", ' | ')
Record-Check 'cross_env_cwd_paths_and_equivalent_switch' ($okTrans -and $okSwitch) ("ec=$ec target=$destTarget win=$($bKv['TR_WIN']) wsl=$($bKv['TR_WSL']) posix=$($bKv['TR_POSIX']) after_env=$($aKv['ENV_KIND'])")

$reportPath = Join-Path $outRoot 'phase4b_interoperability_results.json'
[IO.File]::WriteAllText($reportPath, ($results | ConvertTo-Json -Depth 4), [Text.Encoding]::ASCII)
if (-not $allOk) { throw 'One or more Phase4B_Interoperability checks failed.' }
Write-Host "Phase4B_Interoperability ALL PASSED -> $reportPath"
