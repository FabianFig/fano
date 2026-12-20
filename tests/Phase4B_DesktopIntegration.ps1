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

$workDir = Join-Path $outRoot 'Drop Target Dir'
New-Item -ItemType Directory -Force $workDir | Out-Null
$dropFileA = Join-Path $workDir 'first file.txt'
$dropFileB = Join-Path $workDir 'second&name.txt'
[IO.File]::WriteAllText($dropFileA, 'a', [Text.Encoding]::ASCII)
[IO.File]::WriteAllText($dropFileB, 'b', [Text.Encoding]::ASCII)

$cfgPath = Join-Path $outRoot 'desktop_cfg.toml'
[IO.File]::WriteAllText($cfgPath, @"
default_profile = "cmd"
[desktop]
file_drop = true
path_quoting = "auto"
confirm_external_links = true
"@, [Text.Encoding]::ASCII)

$snap0 = Join-Path $outRoot 'desk_before_enter.txt'
$snap1 = Join-Path $outRoot 'desk_s1.txt'
$snap2 = Join-Path $outRoot 'desk_s2.txt'
$snapTerm = Join-Path $outRoot 'desk_term.txt'
$dScript = Join-Path $outRoot 'desk_script.txt'
Remove-Item $snap0,$snap1,$snap2,$snapTerm -Force -ErrorAction SilentlyContinue

# Test safe drop quoting (without auto-executing Enter), translated copy to WSL/POSIX/Windows, Explorer dir validation, and blocked malicious OSC 8 URI
[IO.File]::WriteAllText($dScript, @"
wait_text_strict > 5000
type echo DROP_LINE: 
simulate_drop $dropFileA; $dropFileB
wait_ms 150
snapshot $snap0
enter
wait_text_strict DROP_LINE: 4000
copy_path_wsl
wait_ms 100
open_explorer_check
wait_ms 80
snapshot_interop $snap1
type set "DK=DK_"
enter
type echo %DK%NO_AUTO_EXEC_END
enter
wait_text_strict DK_NO_AUTO_EXEC_END 4000
open_hyperlink javascript:alert(1)
wait_ms 80
snapshot_interop $snap2
snapshot $snapTerm
quit
"@, [Text.Encoding]::ASCII)

$ec = Invoke-BoundedTerminal 'desktop-integration' @('--config', $cfgPath, '--cwd', $workDir, '--test-script', $dScript, '--stay-open')
$preEnterTxt = Get-Content $snap0 -Raw
$kv1 = Parse-LineKV (Get-Content $snap1 -Raw)
$kv2 = Parse-LineKV (Get-Content $snap2 -Raw)
$termTxt = Get-Content $snapTerm -Raw

$okDrop = ($kv1['LAST_DROP'] -match '^"[^"]+first file\.txt" "[^"]+second&name\.txt"$') -and ($preEnterTxt -match 'echo DROP_LINE:') -and ($termTxt -match 'first file\.txt')
$okClipWsl = ($kv1['CLIPBOARD'] -match '^/mnt/[a-z]/.*Drop Target Dir$')
$okExp = ($kv1['STATUS'] -match 'Explorer target:')
$okLinkBlock = ($kv2['STATUS'] -match 'Hyperlink blocked:')
$okTermClean = ($ec -eq 0) -and ($termTxt -match 'DK_NO_AUTO_EXEC_END')

Record-Check 'drop_quoting_no_auto_exec' $okDrop ("last_drop=$($kv1['LAST_DROP'])")
Record-Check 'clipboard_translated_wsl_path' $okClipWsl ("clipboard=$($kv1['CLIPBOARD'])")
Record-Check 'explorer_directory_validated' $okExp ("status=$($kv1['STATUS'])")
Record-Check 'unsafe_hyperlink_scheme_blocked' $okLinkBlock ("status=$($kv2['STATUS'])")
Record-Check 'session_healthy_after_desktop_ops' $okTermClean ("ec=$ec")

$reportPath = Join-Path $outRoot 'phase4b_desktop_results.json'
[IO.File]::WriteAllText($reportPath, ($results | ConvertTo-Json -Depth 4), [Text.Encoding]::ASCII)
if (-not $allOk) { throw 'One or more Phase4B_DesktopIntegration checks failed.' }
Write-Host "Phase4B_DesktopIntegration ALL PASSED -> $reportPath"
