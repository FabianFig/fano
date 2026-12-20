param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/phase3b-tests'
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

function Invoke-CliCapture([string]$File, [string[]]$ArgList) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $File
    $psi.Arguments = Format-WinArgs $ArgList
    $psi.WorkingDirectory = $repoRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    if (-not $p.WaitForExit(10000)) {
        $p.Kill()
        throw "CLI timed out: $File $($psi.Arguments)"
    }
    return @{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

function Invoke-BoundedTerminal([string]$Name, [string[]]$ArgList, [int]$TimeoutMs = 20000) {
    $argStr = Format-WinArgs $ArgList
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "[$Name] Timed out after ${TimeoutMs}ms"
    }
    return $proc.ExitCode
}

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string]$Name, [bool]$Passed, [string]$Detail) {
    $results.Add([PSCustomObject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Output ("[{0}] {1}: {2}" -f $tag, $Name, $Detail)
    if (-not $Passed) {
        throw "Phase 3B check failed: $Name ($Detail)"
    }
}

# 1. Kitty dry-run preview & compatibility report
$validKitty = (Resolve-Path 'tests/fixtures/kitty/valid_kitty.conf').Path
$dryOutTarget = Join-Path $outRoot 'never_written_dry.toml'
if (Test-Path $dryOutTarget) { Remove-Item $dryOutTarget -Force }
$rDry = Invoke-CliCapture $exePath @('--import-kitty', $validKitty, '--output', $dryOutTarget, '--dry-run')
$okDry = ($rDry.ExitCode -eq 0) -and (-not (Test-Path $dryOutTarget)) -and $rDry.StdOut.Contains('Kitty Import Compatibility Report') -and $rDry.StdOut.Contains('DWM blur radius is OS-controlled') -and $rDry.StdOut.Contains('--- TOML Preview ---')
Add-Result 'kitty_import_dry_run' $okDry ("exit=$($rDry.ExitCode) file_created=$(Test-Path $dryOutTarget)")

# 2. Overwrite protection + --force + --check-config validation of emitted TOML
$impTarget = Join-Path $outRoot 'imported_kitty.toml'
'KEEP_EXISTING_SENTINEL = true' | Set-Content $impTarget -Encoding UTF8
$rNoForce = Invoke-CliCapture $exePath @('--import-kitty', $validKitty, '--output', $impTarget)
$stillSentinel = ((Get-Content $impTarget -Raw).Trim() -eq 'KEEP_EXISTING_SENTINEL = true')
Add-Result 'kitty_import_overwrite_guard' ($rNoForce.ExitCode -eq 1 -and $stillSentinel) ("exit=$($rNoForce.ExitCode) sentinel_intact=$stillSentinel")

$rForce = Invoke-CliCapture $exePath @('--import-kitty', $validKitty, '--output', $impTarget, '--force')
$rCheckImp = Invoke-CliCapture $exePath @('--config', $impTarget, '--check-config')
Add-Result 'kitty_import_force_and_toml_valid' ($rForce.ExitCode -eq 0 -and $rCheckImp.ExitCode -eq 0) ("import_exit=$($rForce.ExitCode) check_exit=$($rCheckImp.ExitCode)")

# 3. Kitty include cycle + unsafe directive rejection
$cycleKitty = (Resolve-Path 'tests/fixtures/kitty/cycle_a.conf').Path
$rCycle = Invoke-CliCapture $exePath @('--import-kitty', $cycleKitty, '--dry-run')
$okCycle = ($rCycle.ExitCode -eq 1) -and $rCycle.StdOut.Contains('circular include cycle detected') -and $rCycle.StdOut.Contains('[Rejected]') -and $rCycle.StdOut.Contains('watcher') -and $rCycle.StdOut.Contains('launch')
Add-Result 'kitty_import_cycle_and_reject' $okCycle ("exit=$($rCycle.ExitCode)")

# 4. Binding conflict & unsafe executable TOML key rejection (--check-config)
$conflictToml = Join-Path $outRoot 'conflict.toml'
@"
launch = "calc.exe"
[keybindings]
"ctrl+shift+k" = "copy"
"shift+ctrl+k" = "paste"
"@ | Set-Content $conflictToml -Encoding UTF8
$rConf = Invoke-CliCapture $exePath @('--config', $conflictToml, '--check-config')
$okConf = ($rConf.ExitCode -eq 1) -and $rConf.StdErr.Contains('rejected') -and $rConf.StdErr.Contains('conflicting duplicate')
Add-Result 'toml_conflict_and_trust_reject' $okConf ("exit=$($rConf.ExitCode)")

# 5. Runtime font zoom, opacity, focus mode, and BEL tracking
$rtSnap0 = Join-Path $outRoot 'rt_init.snap.txt'
$rtSnapZoom = Join-Path $outRoot 'rt_zoom.snap.txt'
$rtSnapFocus = Join-Path $outRoot 'rt_focus.snap.txt'
$rtDiag = Join-Path $outRoot 'rt.diag.json'
$rtScript = Join-Path $outRoot 'rt.script'
@"
wait_ms 600
type pwsh -NoProfile -Command "[Console]::Write([char]7 + 'BEL_' + 'MARK' + [Environment]::NewLine)"
enter
wait_text BEL_MARK 8000
wait_ms 100
snapshot $rtSnap0
exec_action font_increase
exec_action font_increase
wait_ms 150
snapshot $rtSnapZoom
exec_action font_reset
exec_action opacity_decrease
exec_action opacity_decrease
exec_action toggle_focus_mode
wait_ms 150
snapshot $rtSnapFocus
quit
"@ | Set-Content $rtScript -Encoding UTF8

$rcRt = Invoke-BoundedTerminal 'runtime_zoom_opacity_focus_bell' @('--no-config', '--profile', 'cmd', '--test-script', $rtScript, '--diag-out', $rtDiag) 20000
$jRt = Get-Content $rtDiag -Raw | ConvertFrom-Json
$s0 = [IO.File]::ReadAllText($rtSnap0, [Text.Encoding]::UTF8)
$sZ = [IO.File]::ReadAllText($rtSnapZoom, [Text.Encoding]::UTF8)
$sF = [IO.File]::ReadAllText($rtSnapFocus, [Text.Encoding]::UTF8)

$c0 = [int]([regex]::Match($s0, 'COLS=(\d+)').Groups[1].Value)
$r0 = [int]([regex]::Match($s0, 'ROWS=(\d+)').Groups[1].Value)
$b0 = [int]([regex]::Match($s0, 'BELLS=(\d+)').Groups[1].Value)
$cZ = [int]([regex]::Match($sZ, 'COLS=(\d+)').Groups[1].Value)
$rZ = [int]([regex]::Match($sZ, 'ROWS=(\d+)').Groups[1].Value)
$rF = [int]([regex]::Match($sF, 'ROWS=(\d+)').Groups[1].Value)

$okRt = ($rcRt -eq 0) -and ($b0 -ge 1) -and ($cZ -lt $c0) -and ($rZ -lt $r0) -and ($rF -gt $r0) -and ([bool]$jRt.focus_mode) -and ([Math]::Abs([double]$jRt.background_opacity - 0.68) -lt 0.02) -and ([Math]::Abs([double]$jRt.font_size - 11.0) -lt 0.1)
Add-Result 'runtime_zoom_opacity_focus_bell' $okRt ("bells=$b0 cols:$c0->$cZ rows:$r0->$rZ->$rF opacity=$($jRt.background_opacity) focus=$($jRt.focus_mode)")

# 6. Atomic configuration reload + invalid rollback preserving live session & scrollback
$relCfg = Join-Path $outRoot 'reload_live.toml'
@"
default_profile = "cmd"
[font]
family = "Cascadia Code"
size = 11.0
[window]
background_opacity = 0.80
[bell]
mode = "none"
[cursor]
text_color = "#102030"
"@ | Set-Content $relCfg -Encoding UTF8

$relSnapStage1 = Join-Path $outRoot 'reload_stage1.snap.txt'
$relSnapGood = Join-Path $outRoot 'reload_good.snap.txt'
$relSnapBad = Join-Path $outRoot 'reload_bad.snap.txt'
$relDiag = Join-Path $outRoot 'reload.diag.json'
$relScript = Join-Path $outRoot 'reload.script'
foreach ($old in @($relSnapStage1, $relSnapGood, $relSnapBad)) {
    if (Test-Path $old) { Remove-Item $old -Force }
}
@"
wait_ms 600
type for /l %i in (1,1,45) do @echo SB_KEEP_%i
enter
wait_text SB_KEEP_45 6000
snapshot $relSnapStage1
wait_ms 600
exec_action reload_config
wait_ms 250
scroll_top
wait_ms 100
snapshot $relSnapGood
scroll_bottom
wait_ms 600
exec_action reload_config
wait_ms 200
type echo SURVIVED_BAD_RELOAD
enter
wait_text SURVIVED_BAD_RELOAD 6000
wait_ms 100
snapshot $relSnapBad
quit
"@ | Set-Content $relScript -Encoding UTF8

$argRel = Format-WinArgs @('--config', $relCfg, '--profile', 'cmd', '--test-script', $relScript, '--diag-out', $relDiag)
$pRel = Start-Process -FilePath $exePath -ArgumentList $argRel -WorkingDirectory $binDir -PassThru
$swStage = [System.Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path $relSnapStage1) -and $swStage.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 30 }
@"
default_profile = "cmd"
theme = "high_contrast"
[font]
family = "Cascadia Code"
size = 14.0
[window]
background_opacity = 0.65
[bell]
mode = "visual"
"@ | Set-Content $relCfg -Encoding UTF8

while (-not (Test-Path $relSnapGood) -and $swStage.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 30 }
'default_profile = "unterminated' | Set-Content $relCfg -Encoding UTF8

if (-not $pRel.WaitForExit(20000)) {
    try { Stop-Process -Id $pRel.Id -Force -ErrorAction SilentlyContinue } catch {}
    throw 'atomic_reload test timed out'
}

$jRel = Get-Content $relDiag -Raw | ConvertFrom-Json
$sg = [IO.File]::ReadAllText($relSnapGood, [Text.Encoding]::UTF8)
$sb = [IO.File]::ReadAllText($relSnapBad, [Text.Encoding]::UTF8)
$okRel = ($pRel.ExitCode -eq 0) -and $sg.Contains('SB_KEEP_1') -and $sb.Contains('SURVIVED_BAD_RELOAD') -and ([Math]::Abs([double]$jRel.font_size - 14.0) -lt 0.1) -and ([Math]::Abs([double]$jRel.background_opacity - 0.65) -lt 0.02)
Add-Result 'atomic_reload_and_rollback' $okRel ("exit=$($pRel.ExitCode) sb_keep=$($sg.Contains('SB_KEEP_1')) survived=$($sb.Contains('SURVIVED_BAD_RELOAD')) size=$($jRel.font_size) op=$($jRel.background_opacity)")

Write-Output ''
Write-Output ("Phase 3B suite finished: {0} checks passed." -f $results.Count)
