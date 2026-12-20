param(
    [string]$Exe = 'build/release-safe/bin/fano.exe',
    [string]$OutDir = 'cache/integration-results'
)

$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
$verifyExe = Join-Path $binDir 'verify_gfx_disabled.exe'

New-Item -ItemType Directory -Force $OutDir | Out-Null
$outRoot = (Resolve-Path $OutDir).Path

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') {
            '"' + ($_.Replace('"', '\"')) + '"'
        } elseif ($_ -eq '') {
            '""'
        } else {
            $_
        }
    }) -join ' '
}

function Invoke-BoundedTerminal([string]$Name, [string[]]$ArgList, [int]$TimeoutMs = 15000) {
    $argStr = Format-WinArgs $ArgList
    $proc = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $binDir -PassThru
    $exited = $proc.WaitForExit($TimeoutMs)
    if (-not $exited) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "[$Name] Timed out after ${TimeoutMs}ms"
    }
    return $proc.ExitCode
}

function Invoke-CliCapture([string]$File, [string[]]$ArgList) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $File
    $psi.Arguments = Format-WinArgs $ArgList
    $psi.WorkingDirectory = (Split-Path -Parent $File)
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
    return @{
        ExitCode = $p.ExitCode
        StdOut = $stdout
        StdErr = $stderr
    }
}

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string]$Name, [bool]$Passed, [string]$Detail) {
    $results.Add([PSCustomObject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Output ("[{0}] {1}: {2}" -f $tag, $Name, $Detail)
    if (-not $Passed) {
        throw "Integration check failed: $Name ($Detail)"
    }
}

# 1. Graphics-disabled binary preflight
$vRes = Invoke-CliCapture $verifyExe @()
$vText = ($vRes.StdOut + "`n" + $vRes.StdErr).Trim()
Add-Result 'gfx_disabled_binary' ($vRes.ExitCode -eq 0 -and $vText -match 'PASS clean teardown') $vText

# 2. Standalone portable directory execution outside repo tree
$portableDir = Join-Path $env:TEMP ("term_phase2_portable_" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $portableDir | Out-Null
try {
    Copy-Item (Join-Path $binDir 'fano.exe') $portableDir -Force
    Copy-Item (Join-Path $binDir 'ghostty-vt.dll') $portableDir -Force
    Copy-Item (Join-Path $binDir 'default.toml') $portableDir -Force

    $pExe = Join-Path $portableDir 'fano.exe'
    $rCheck = Invoke-CliCapture $pExe @('--check-config')
    $rProfs = Invoke-CliCapture $pExe @('--list-profiles')

    $pDiag = Join-Path $outRoot 'portable.diag.json'
    $pSnap = Join-Path $outRoot 'portable.snap.txt'
    $pScript = Join-Path $outRoot 'portable.script'
@"
wait_text PORTABLE_RUN_OK 6000
snapshot $pSnap
quit
"@ | Set-Content $pScript -Encoding UTF8

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $pExe
    $psi.Arguments = Format-WinArgs @('--no-config', '--profile', 'cmd', '--shell-args', '/d /k echo PORTABLE_RUN_OK', '--test-script', $pScript, '--diag-out', $pDiag)
    $psi.WorkingDirectory = $portableDir
    $pProc = [System.Diagnostics.Process]::Start($psi)
    if (-not $pProc.WaitForExit(12000)) {
        $pProc.Kill()
        throw 'Portable GUI launch timed out'
    }
    $snapTxt = if (Test-Path $pSnap) { Get-Content $pSnap -Raw } else { '' }
    $diagObj = if (Test-Path $pDiag) { Get-Content $pDiag -Raw | ConvertFrom-Json } else { $null }
    $okPortable = ($rCheck.ExitCode -eq 0) -and ($rProfs.ExitCode -eq 0) -and ($snapTxt -match 'PORTABLE_RUN_OK') -and ($snapTxt -match 'STORAGE_CAP=0') -and ($diagObj.frames_presented -ge 1)
    Add-Result 'portable_standalone' $okPortable ("frames=$($diagObj.frames_presented) profiles=$($rProfs.StdOut -match 'cmd: available=True')")
} finally {
    Remove-Item $portableDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 3. TOML config validation & non-destructive error recovery
$validCfg = Join-Path $outRoot 'valid.toml'
@"
default_profile = "cmd"
[terminal]
conpty_backend = "inbox"
scrollback_lines = 15000
[font]
family = "Cascadia Code"
size = 11.5
weight = "medium"
[window]
backdrop = "mica"
background_opacity = 0.88
[env]
TOML_PHASE2_ENV = "OK_VAL"
"@ | Set-Content $validCfg -Encoding UTF8

$rValid = Invoke-CliCapture $exePath @('--config', $validCfg, '--check-config')
Add-Result 'config_valid_toml' ($rValid.ExitCode -eq 0 -and $rValid.StdOut -match "backdrop='mica'") ($rValid.StdOut.Trim())

$badSynCfg = Join-Path $outRoot 'bad_syntax.toml'
'default_profile = "unterminated' | Set-Content $badSynCfg -Encoding UTF8
$rBadSyn = Invoke-CliCapture $exePath @('--config', $badSynCfg, '--check-config')
$origStillIntact = (Get-Content $badSynCfg -Raw).Trim() -eq 'default_profile = "unterminated'
Add-Result 'config_syntax_recovery' ($rBadSyn.ExitCode -eq 1 -and $origStillIntact -and ($rBadSyn.StdErr -match 'error')) 'Syntax failure exits 1, reports diagnostic, leaves file untouched'

$badValCfg = Join-Path $outRoot 'bad_values.toml'
@"
default_profile = "pwsh"
[font]
size = "bogus"
weight = "bogus"
[window]
background_opacity = "bad"
"@ | Set-Content $badValCfg -Encoding UTF8
$rBadVal = Invoke-CliCapture $exePath @('--config', $badValCfg, '--check-config')
Add-Result 'config_value_recovery' ($rBadVal.ExitCode -eq 1 -and ($rBadVal.StdErr -match 'error') -and ($rBadVal.StdOut -match "backdrop='acrylic'")) 'Invalid values rejected cleanly while defaults recovered'

# Invalid TOML still launches safely using fallback defaults
$recSnap = Join-Path $outRoot 'recovery_launch.snap.txt'
$recScript = Join-Path $outRoot 'recovery_launch.script'
@"
wait_text REC_OK 6000
snapshot $recSnap
quit
"@ | Set-Content $recScript -Encoding UTF8
$rcRec = Invoke-BoundedTerminal 'invalid_cfg_launch' @('--config', $badSynCfg, '--profile', 'cmd', '--shell-args', '/d /k echo REC_OK', '--test-script', $recScript)
$recTxt = Get-Content $recSnap -Raw
Add-Result 'config_recovery_launch' ($rcRec -eq 0 -and $recTxt -match 'REC_OK') 'Malformed TOML still launches functional session with defaults'

# 4. Unicode CWD, argument quoting, and [env] isolation
$uniLeaf = 'Caf' + [char]0x00E9 + '_' + [char]0x03A9 + '_Dir'
$uniDir = Join-Path $outRoot $uniLeaf
New-Item -ItemType Directory -Force $uniDir | Out-Null
$envSnap = Join-Path $outRoot 'env_unicode.snap.txt'
$envScript = Join-Path $outRoot 'env_unicode.script'
@"
wait_ms 600
type `$e = "TP=" + `$env:TERM_PROGRAM + "|CWD=" + (Split-Path -Leaf (Get-Location)) + "|CUST=" + `$env:P2_VAR; Write-Output ("ENV_" + `$e)
enter
wait_text ENV_TP=terminal 6000
wait_ms 150
snapshot $envSnap
quit
"@ | Set-Content $envScript -Encoding UTF8
$rcEnv = Invoke-BoundedTerminal 'env_unicode_cwd' @('--no-config', '--profile', 'pwsh', '--cwd', $uniDir, '--env', 'P2_VAR=Space Val', '--test-script', $envScript)
$envTxt = [System.IO.File]::ReadAllText($envSnap, [System.Text.Encoding]::UTF8)
Add-Result 'env_and_unicode_cwd' ($rcEnv -eq 0 -and $envTxt.Contains("ENV_TP=fano|CWD=$uniLeaf|CUST=Space Val")) 'Verified TERM_PROGRAM, custom env with space, and Unicode CWD'

# 5. Interactive input, backspace, history, Ctrl+C, selection + Win32 clipboard copy/paste, alt-screen, resize
$intSnap = Join-Path $outRoot 'interactive.snap.txt'
$intDiag = Join-Path $outRoot 'interactive.diag.json'
$intScript = Join-Path $outRoot 'interactive.script'
@"
wait_ms 900
type Write-Output ("ED" + "IT_VAL")
type x
backspace
enter
wait_text EDIT_VAL 6000
up
enter
wait_ms 300
type Write-Output ("SLEEP_" + "STARTED"); Start-Sleep -Seconds 30
enter
wait_text_strict SLEEP_STARTED 6000
ctrl_c
wait_ms 400
type Write-Output ("AF" + "TER_CTRL_C")
enter
wait_text AFTER_CTRL_C 6000
select 0 1 18 2
copy
wait_ms 100
type Write-Output ("PASTE_RES=" + (Get-Clipboard).Length)
enter
wait_text PASTE_RES= 4000
type Write-Output ("ALT_" + "RESTORE_MARK")
enter
wait_text ALT_RESTORE_MARK 4000
type [Console]::Write([char]27 + "[?1049hALT_" + "SCR_SECRET" + [char]27 + "[?1049l")
enter
wait_ms 400
resize 940 620
wait_ms 300
resize 1160 720
wait_ms 300
snapshot $intSnap
quit
"@ | Set-Content $intScript -Encoding UTF8
$rcInt = Invoke-BoundedTerminal 'interactive_core' @('--no-config', '--profile', 'pwsh', '--shell-args', '-NoLogo -NoProfile', '--test-script', $intScript, '--diag-out', $intDiag) 25000
$intTxt = [System.IO.File]::ReadAllText($intSnap, [System.Text.Encoding]::UTF8)
$intJson = Get-Content $intDiag -Raw | ConvertFrom-Json
$okInt = ($rcInt -eq 0) -and ($intTxt -match '(?m)^EDIT_VAL\r?$') -and ($intTxt -match '(?m)^AFTER_CTRL_C\r?$') -and ($intTxt -match '(?m)^PASTE_RES=[1-9]\d*\r?$') -and ($intTxt -match '(?m)^ALT_RESTORE_MARK\r?$') -and (-not $intTxt.Contains('ALT_SCR_SECRET')) -and ($intJson.resize_ops_executed -ge 2)
Add-Result 'interactive_core_suite' $okInt ("resize_ops=$($intJson.resize_ops_executed) frames=$($intJson.frames_presented)")

# 6. Scrollback retention & viewport navigation
$sbUpSnap = Join-Path $outRoot 'scrollback_up.snap.txt'
$sbBotSnap = Join-Path $outRoot 'scrollback_bot.snap.txt'
$sbScript = Join-Path $outRoot 'scrollback.script'
@"
wait_ms 500
type for /l %i in (1,1,120) do @echo SB_LINE_%i
enter
wait_text SB_LINE_120 6000
wait_ms 150
scroll -40
wait_ms 300
snapshot $sbUpSnap
scroll_bottom
wait_ms 300
snapshot $sbBotSnap
quit
"@ | Set-Content $sbScript -Encoding UTF8
$rcSb = Invoke-BoundedTerminal 'scrollback' @('--no-config', '--profile', 'cmd', '--test-script', $sbScript)
$sbUpTxt = [System.IO.File]::ReadAllText($sbUpSnap, [System.Text.Encoding]::UTF8)
$sbBotTxt = [System.IO.File]::ReadAllText($sbBotSnap, [System.Text.Encoding]::UTF8)
$okSb = ($rcSb -eq 0) -and ($sbUpTxt -match 'VISIBLE=false') -and ($sbBotTxt -match 'VISIBLE=true') -and $sbBotTxt.Contains('SB_LINE_1') -and $sbBotTxt.Contains('SB_LINE_120')
Add-Result 'scrollback_viewport' $okSb 'Scrollback retains lines 1..120; scroll-up hides viewport cursor; scroll-bottom restores cursor'

# 7. Close while child busy (verify zero orphaned child processes)
$busyScript = Join-Path $outRoot 'busy_close.script'
@"
wait_ms 700
type Start-Sleep -Seconds 45
enter
wait_ms 300
quit
"@ | Set-Content $busyScript -Encoding UTF8
$prePids = @(Get-Process pwsh -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
$rcBusy = Invoke-BoundedTerminal 'busy_close' @('--no-config', '--profile', 'pwsh', '--test-script', $busyScript)
Start-Sleep -Milliseconds 300
$postPids = @(Get-Process pwsh -ErrorAction SilentlyContinue | Where-Object { $prePids -notcontains $_.Id })
$okBusy = ($rcBusy -eq 0 -and $postPids.Count -eq 0)
Add-Result 'busy_child_cleanup' $okBusy ("orphan_new_pwsh=$($postPids.Count)")

# 8. Preserved mouse/hover diagnostics across backdrop modes
foreach ($bm in @('acrylic', 'none', 'opaque')) {
    $mDiag = Join-Path $outRoot "mouse_$bm.diag.json"
    $mScript = Join-Path $outRoot "mouse_$bm.script"
@"
wait_text MOUSE_READY 5000
sweep_mouse
wait_ms 200
quit
"@ | Set-Content $mScript -Encoding UTF8
    $rcM = Invoke-BoundedTerminal "mouse_$bm" @('--no-config', '--backdrop', $bm, '--profile', 'cmd', '--shell-args', '/d /k echo MOUSE_READY', '--test-script', $mScript, '--diag-out', $mDiag)
    $mj = Get-Content $mDiag -Raw | ConvertFrom-Json
    Add-Result "mouse_diag_$bm" ($rcM -eq 0 -and $mj.diag_client_mouse_renders -eq 0) ("client_mouse_renders=$($mj.diag_client_mouse_renders) nc=$($mj.diag_ncmousemove_count)")
}

# 9. Repeated launch & shutdown handle-count trend (25 cycles)
$hList = [System.Collections.Generic.List[int]]::new()
for ($c = 1; $c -le 25; $c++) {
    $cDiag = Join-Path $outRoot 'cycle.diag.json'
    $rcC = Invoke-BoundedTerminal "cycle_$c" @('--no-config', '--profile', 'cmd', '--shell-args', '/d /c exit 0', '--diag-out', $cDiag) 10000
    if ($rcC -ne 0) { throw "Cycle $c failed with exit $rcC" }
    $cj = Get-Content $cDiag -Raw | ConvertFrom-Json
    $hList.Add([int]$cj.handle_count)
}
$hMin = ($hList | Measure-Object -Minimum).Minimum
$hMax = ($hList | Measure-Object -Maximum).Maximum
Add-Result 'cycle_25_handle_trend' ($hMax - $hMin -lt 64) ("cycles=25 handle_min=$hMin handle_max=$hMax")

Write-Output ''
Write-Output ("All {0} integration checks passed." -f $results.Count)
