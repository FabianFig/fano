param(
    [string]$Exe = 'build/candidate/release-safe/bin/fano-gfx.exe',
    [string]$OutDir = 'cache/phase5-candidate-tests',
    [string]$Scenario = '*',
    [switch]$Fastfetch,
    [switch]$FastfetchReplay,
    [switch]$Scale,
    [switch]$Endurance,
    [switch]$Production,
    [switch]$Transactions,
    [switch]$Recovery,
    [switch]$Capture,
    [switch]$Hidden
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$probe = Join-Path $root 'emit.ps1'
$psExe = (Get-Command powershell.exe).Source
$esc = [char]27
$st = "$esc\"

Add-Type -AssemblyName System.Drawing
function New-Plot([string]$File, [int]$Width = 640, [int]$Height = 480, [string]$Kind = 'line') {
    $bmp = New-Object Drawing.Bitmap(640, 480, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $g = [Drawing.Graphics]::FromImage($bmp)
        $pen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(255, 70, 242, 162), 6)
        try {
            $g.Clear([Drawing.Color]::FromArgb(192, 18, 34, 58))
            $g.DrawLine([Drawing.Pens]::White, 52, 421, 610, 421)
            $g.DrawLine([Drawing.Pens]::White, 52, 421, 52, 42)
            if ($Kind -eq 'line' -or $Kind -eq 'scatter') {
                $points = foreach ($x in 52..604) {
                    New-Object Drawing.PointF($x, (230 + 110 * [Math]::Sin($x / 75.0)))
                }
                if ($Kind -eq 'line') {
                    $g.DrawLines($pen, [Drawing.PointF[]]$points)
                } else {
                    for ($j = 0; $j -lt $points.Count; $j += 11) {
                        $g.FillEllipse([Drawing.Brushes]::Aquamarine, $points[$j].X, $points[$j].Y + (($j * 17) % 75) - 36, 9, 9)
                    }
                }
            } elseif ($Kind -eq 'histogram') {
                for ($j = 0; $j -lt 15; $j++) {
                    $value = [int](300 * [Math]::Exp(-[Math]::Pow(($j - 7) / 4.0, 2)))
                    $g.FillRectangle([Drawing.Brushes]::Aquamarine, 65 + 35 * $j, 420 - $value, 31, $value)
                }
            } elseif ($Kind -eq 'mask') {
                $g.FillEllipse([Drawing.Brushes]::SteelBlue, 120, 70, 310, 260)
                $g.DrawRectangle($pen, 120, 70, 310, 260)
                $g.FillEllipse([Drawing.Brushes]::Coral, 335, 198, 180, 165)
                $g.DrawRectangle($pen, 335, 198, 180, 165)
            } else {
                for ($x = 0; $x -lt 8; $x++) {
                    for ($y = 0; $y -lt 8; $y++) {
                        $strength = if ($Kind -eq 'confusion') { 230 - 27 * [Math]::Abs($x - $y) } else { 45 + 25 * (($x * 3 + $y) % 8) }
                        $brush = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(255, $strength, 88, 255 - $strength))
                        try { $g.FillRectangle($brush, 66 + 57 * $x, 56 + 44 * $y, 56, 43) } finally { $brush.Dispose() }
                        if ($Kind -eq 'confusion') {
                            $g.DrawString(($strength / 10).ToString('0'), [Drawing.SystemFonts]::DefaultFont,
                                [Drawing.Brushes]::White, 72 + 57 * $x, 65 + 44 * $y)
                        }
                    }
                }
            }
            $g.DrawString("Synthetic $Kind", [Drawing.SystemFonts]::DefaultFont, [Drawing.Brushes]::White, 64, 28)
        } finally {
            $pen.Dispose()
            $g.Dispose()
        }
        if ($Width -eq 640 -and $Height -eq 480) {
            $bmp.Save($File, [Drawing.Imaging.ImageFormat]::Png)
        } else {
            $small = New-Object Drawing.Bitmap($bmp, $Width, $Height)
            try { $small.Save($File, [Drawing.Imaging.ImageFormat]::Png) } finally { $small.Dispose() }
        }
    } finally {
        $bmp.Dispose()
    }
}

function New-Kitty([string]$Header, [byte[]]$Bytes) {
    $encoded = [Convert]::ToBase64String($Bytes)
    $result = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $encoded.Length; $i += 4096) {
        $count = [Math]::Min(4096, $encoded.Length - $i)
        $more = [int](($i + $count) -lt $encoded.Length)
        $keys = if ($i -eq 0) { "$Header,m=$more" } else { "m=$more" }
        [void]$result.Append($esc).Append('_G').Append($keys).Append(';')
        [void]$result.Append($encoded, $i, $count).Append($st)
    }
    $result.ToString()
}

@'
param([string]$Fixture, [string]$LogoType, [string]$Logo, [string]$FastfetchConfig)
$ErrorActionPreference = 'Stop'
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class GraphicsFixtureConsole {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint attributes, IntPtr template);
    [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr handle, uint mode);
    [DllImport("kernel32.dll")] public static extern bool WriteFile(IntPtr handle, byte[] bytes, uint count, out uint written, IntPtr overlapped);
    [DllImport("kernel32.dll")] public static extern bool ReadFile(IntPtr handle, byte[] bytes, uint count, out uint read, IntPtr overlapped);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
}
"@
$stdout = [GraphicsFixtureConsole]::CreateFile('CONOUT$', [uint32]3221225472, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
if ($stdout -eq [IntPtr](-1)) { exit 27 }
$caseName = [IO.Path]::GetFileNameWithoutExtension($Fixture)
$query = $caseName -in @('preview_query','preview_size_query','preview_fresh_gpu_limit')
$transaction = $caseName -like 'transaction_*'
$recovery = $caseName -like 'recovery_*'
$concurrent = $caseName -eq 'transaction_concurrent'
$flood = $caseName -in @('transaction_close','transaction_shutdown')
$responsePattern = switch ($caseName) {
    'preview_size_query' { '\x1b\[4;[1-9][0-9]*;[1-9][0-9]*t' }
    'preview_fresh_gpu_limit' { '\x1b_Gi=41,p=4;OK\x1b\\' }
    default { '\x1b_Gi=31;OK\x1b\\' }
}
$inputHandle = [IntPtr](-1)
try {
    if (-not [GraphicsFixtureConsole]::SetConsoleMode($stdout, 7)) { exit 28 }
    if ($query -or $transaction -or $recovery) {
        $inputHandle = [GraphicsFixtureConsole]::CreateFile('CONIN$', [uint32]3221225472, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
        if ($inputHandle -eq [IntPtr](-1) -or -not [GraphicsFixtureConsole]::SetConsoleMode($inputHandle, 512)) { exit 31 }
    }
    if ($LogoType) {
        $command = 'fastfetch --config "{0}" --pipe false --logo "{1}" --logo-type {2} --logo-height 12 --logo-width 32 --logo-cache false --show-errors' -f $FastfetchConfig, $Logo, $LogoType
        $replay = [IO.Path]::GetFileNameWithoutExtension($Fixture).EndsWith('_replay')
        $destination = if ($replay) { '"{0}.raw"' -f $Fixture } else { 'CONOUT$' }
        $command += " > $destination"
        & cmd.exe /d /c $command
        if ($LASTEXITCODE -ne 0) { exit 30 }
        $marker = [Text.Encoding]::ASCII.GetBytes([string][char]13 + [char]10 + 'P5_DONE')
        $bytes = if ($replay) { [byte[]]([IO.File]::ReadAllBytes("$Fixture.raw") + $marker) } else { $marker }
    } else {
        $bytes = [IO.File]::ReadAllBytes($Fixture)
    }
    if ($caseName -eq 'transaction_disable') {
        $cfg = [IO.Path]::ChangeExtension($Fixture, 'toml')
        [IO.File]::WriteAllText($cfg, [IO.File]::ReadAllText($cfg).Replace('enabled = true', 'enabled = false'))
    }
    for ($offset = 0; $offset -lt $bytes.Length; $offset += $length) {
        $length = [Math]::Min(12000, $bytes.Length - $offset)
        $chunk = New-Object byte[] $length
        [Array]::Copy($bytes, $offset, $chunk, 0, $length)
        [uint32]$written = 0
        if (-not [GraphicsFixtureConsole]::WriteFile($stdout, $chunk, $chunk.Length, [ref]$written, [IntPtr]::Zero) -or
            $written -ne $chunk.Length) { exit 29 }
    }
    if ($recovery) {
        $esc = [char]27
        $expected = "!${esc}_Gi=1;ENOSPC${esc}\${esc}_Gi=2;ENOSPC${esc}\"
        $reply = ''
        $buffer = New-Object byte[] 128
        while ($reply.Length -lt $expected.Length) {
            [uint32]$read = 0
            if (-not [GraphicsFixtureConsole]::ReadFile($inputHandle, $buffer, $buffer.Length, [ref]$read, [IntPtr]::Zero) -or $read -eq 0) { exit 40 }
            $reply += [Text.Encoding]::ASCII.GetString($buffer,0,$read)
        }
        if ($reply -cne $expected) { exit 41 }
        for ($round = 0; $caseName -ne 'recovery_disable' -and $round -lt 3; $round++) {
            $command = "${esc}_Ga=T,i=4,p=4,s=1,v=1,C=1;/4AAQA==${esc}\"
            $upload = [Text.Encoding]::ASCII.GetBytes($command)
            [uint32]$written = 0
            if (-not [GraphicsFixtureConsole]::WriteFile($stdout,$upload,$upload.Length,[ref]$written,[IntPtr]::Zero)) { exit 42 }
            $ack = ''
            $expectedAck = "${esc}_Gi=4,p=4;OK${esc}\"
            while ($ack.Length -lt $expectedAck.Length) {
                [uint32]$read = 0
                if (-not [GraphicsFixtureConsole]::ReadFile($inputHandle,$buffer,$buffer.Length,[ref]$read,[IntPtr]::Zero) -or $read -eq 0) { exit 43 }
                $ack += [Text.Encoding]::ASCII.GetString($buffer,0,$read)
            }
            if ($ack -cne $expectedAck) { exit 44 }
            $reply += $ack
            if ($round -ge 1) {
                $delete = [Text.Encoding]::ASCII.GetBytes("${esc}_Ga=d,d=I,i=4,q=2${esc}\")
                [void][GraphicsFixtureConsole]::WriteFile($stdout,$delete,$delete.Length,[ref]$written,[IntPtr]::Zero)
            }
        }
        [IO.File]::WriteAllText("$Fixture.reply.$PID", $reply, [Text.Encoding]::ASCII)
        $marker = [Text.Encoding]::ASCII.GetBytes("`r`nP5_RECOVERED`r`n")
        [uint32]$written = 0
        [void][GraphicsFixtureConsole]::WriteFile($stdout,$marker,$marker.Length,[ref]$written,[IntPtr]::Zero)
    } elseif ($flood) {
        $go = New-Object byte[] 1
        [uint32]$read = 0
        if (-not [GraphicsFixtureConsole]::ReadFile($inputHandle, $go, 1, [ref]$read, [IntPtr]::Zero) -or $read -ne 1 -or $go[0] -ne 63) { exit 38 }
        $esc = [char]27
        $burst = [Text.Encoding]::ASCII.GetBytes("`r`nP5_FLOOD`r`n" + ("${esc}_Ga=q,i=31,s=1,v=1;/4AAQA==${esc}\" * 33) + 'P5_UNREACHABLE')
        [uint32]$written = 0
        if (-not [GraphicsFixtureConsole]::WriteFile($stdout, $burst, $burst.Length, [ref]$written, [IntPtr]::Zero) -or $written -ne $burst.Length) { exit 39 }
    } elseif ($transaction) {
        $esc = [char]27
        $st = "$esc\"
        $outcome = if ($caseName -in @('transaction_texture','transaction_view')) { 'ENOSPC' } else { 'OK' }
        $expected = "!${esc}_Gi=7,p=4;$outcome$st${esc}_Gi=7,p=4;OK$st${esc}_Gi=7,p=4;ENOSPC$st"
        if ($caseName -eq 'transaction_disable') { $expected += "${esc}_Gi=7,p=9;OK$st" }
        $reply = ''
        $buffer = New-Object byte[] 128
        while (($concurrent -and ([regex]::Matches($reply, [regex]::Escape($st)).Count -lt 3)) -or
               (-not $concurrent -and $reply.Length -lt $expected.Length)) {
            [uint32]$read = 0
            if (-not [GraphicsFixtureConsole]::ReadFile($inputHandle, $buffer, $buffer.Length, [ref]$read, [IntPtr]::Zero) -or $read -eq 0) { exit 35 }
            $reply += [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
        }
        $suffix = if ($concurrent) { ".$PID" } else { '' }
        [IO.File]::WriteAllText("$Fixture.reply$suffix", $reply, [Text.Encoding]::ASCII)
        $done = 'P5_DONE'
        if ($concurrent -and $reply -ceq $expected) { $done = 'P5_DONE_OK' }
        elseif ($concurrent -and $reply -ceq $expected.Replace('!'+$esc+'_Gi=7,p=4;OK', '!'+$esc+'_Gi=7,p=4;ENOSPC')) { $done = 'P5_DONE_FAIL' }
        elseif ($reply -cne $expected) { exit 36 }
        $marker = [Text.Encoding]::ASCII.GetBytes("`r`n$done")
        [uint32]$written = 0
        if (-not [GraphicsFixtureConsole]::WriteFile($stdout, $marker, $marker.Length, [ref]$written, [IntPtr]::Zero)) { exit 37 }
    } elseif ($query) {
        $reply = ''
        $buffer = New-Object byte[] 64
        for ($i = 0; $i -lt 128 -and $reply -cnotmatch $responsePattern; $i++) {
            [uint32]$read = 0
            if (-not [GraphicsFixtureConsole]::ReadFile($inputHandle, $buffer, $buffer.Length, [ref]$read, [IntPtr]::Zero)) { exit 32 }
            $reply += [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
        }
        if ($reply -cnotmatch $responsePattern) { exit 33 }
        [IO.File]::WriteAllText("$Fixture.reply", $reply, [Text.Encoding]::ASCII)
        $marker = [Text.Encoding]::ASCII.GetBytes('P5_DONE')
        [uint32]$written = 0
        if (-not [GraphicsFixtureConsole]::WriteFile($stdout, $marker, $marker.Length, [ref]$written, [IntPtr]::Zero)) { exit 34 }
    }
} finally {
    [void][GraphicsFixtureConsole]::CloseHandle($stdout)
    if ($inputHandle -ne [IntPtr](-1)) { [void][GraphicsFixtureConsole]::CloseHandle($inputHandle) }
}
if ($caseName -eq 'preview_endurance') { Start-Sleep -Seconds 120 }
else { Start-Sleep -Seconds 25 }
'@ | Set-Content -LiteralPath $probe -Encoding ASCII

$pngPath = Join-Path $root 'synthetic-curve.png'
New-Plot $pngPath
$png = [IO.File]::ReadAllBytes($pngPath)
$rgb = New-Object byte[] (41 * 27 * 3)
for ($i = 0; $i -lt $rgb.Length; $i += 3) {
    $rgb[$i] = 45; $rgb[$i + 1] = 225; $rgb[$i + 2] = 155
}
$rgba = New-Object byte[] (53 * 31 * 4)
for ($i = 0; $i -lt $rgba.Length; $i += 4) {
    $rgba[$i] = 255; $rgba[$i + 1] = 112; $rgba[$i + 2] = 75; $rgba[$i + 3] = 160
}

$kitty = (New-Kitty 'a=T,q=2,f=24,s=41,v=27,i=1,c=10,r=4,C=1' $rgb) +
    "$esc[1;14H" + (New-Kitty 'a=T,q=2,f=32,s=53,v=31,i=2,c=10,r=4,C=1' $rgba) +
    "$esc[7;1H" + (New-Kitty 'a=T,q=2,f=100,i=3,c=40,r=18,C=1' $png) + "$esc[3;27H"
$inline = "$esc]1337;File=inline=1;width=34;height=17;preserveAspectRatio=1:" +
    [Convert]::ToBase64String($png) + $st
$mark = 'P5_DONE'

function Format-WinArgs([string[]]$Items) {
    ($Items | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ }
    }) -join ' '
}

function Quote-Sh([string]$Arg) {
    "'" + $Arg.Replace("'", "'\''") + "'"
}

function Run-Scenario([string]$Name, [string]$Backend, [bool]$Enabled, [string]$Payload,
                      [int]$Images, [int]$Placements, [bool]$DeviceLoss,
                      [string]$LogoType, [string[]]$AdditionalSteps) {
    if ($Name -notlike $Scenario) { return }
    $directShell = $Name -match '_(cmd|powershell|gitbash)$'
    $fixture = Join-Path $root "$Name.vt"
    $config = Join-Path $root "$Name.toml"
    $script = Join-Path $root "$Name.script"
    $diag = Join-Path $root "$Name.json"
    $bmp = Join-Path $root "$Name.bmp"
    $transaction = $Name -like 'transaction_*'
    $body = if ($transaction) { "$Payload`r`nP5_READY" }
            elseif ($Name -in @('preview_query','preview_size_query','preview_fresh_gpu_limit')) { $Payload }
            else { "$Payload$mark" }
    [IO.File]::WriteAllText($fixture, $body, [Text.Encoding]::ASCII)
    $literal = $Enabled.ToString().ToLowerInvariant()
    $limit = switch ($Name) {
        'inbox_cpu_limit' { 'session_cpu_mib = 1' }
        'inbox_gpu_limit' { 'session_gpu_mib = 1' }
        'preview_fresh_gpu_limit' { 'session_gpu_mib = 1' }
        'candidate_invalid_config' { 'session_cpu_mib = -1' }
        default { '' }
    }
    $enabledLine = if ($Name -eq 'candidate_runtime_default') { '' } else { "enabled = $literal" }
    @"
[graphics]
$enabledLine
$limit
[sessions]
confirm_close_busy = false
"@ | Set-Content -LiteralPath $config -Encoding ASCII
    $steps = if ($Name -in @('transaction_close','transaction_shutdown','transaction_concurrent')) { @('wait_text_strict P5_READY 12000') + $AdditionalSteps }
             elseif ($transaction) { @('wait_text_strict P5_READY 12000') + $AdditionalSteps + @("wait_text_strict $mark 12000") }
             else { @("wait_text_strict $mark 12000", 'wait_ms 500') + $AdditionalSteps }
    $placementSnapshot = Join-Path $root "$Name.snap.txt"
    $checkFirstRow = $Name -in @('inbox_iterm_cursor', 'fastfetch_iterm_cmd', 'fastfetch_iterm_preview_cmd',
        'fastfetch_iterm_powershell', 'fastfetch_iterm_gitbash')
    if ($checkFirstRow) {
        if (Test-Path -LiteralPath $placementSnapshot) { Clear-Content -LiteralPath $placementSnapshot }
        $steps += "snapshot $placementSnapshot"
    }
    if ($DeviceLoss) { $steps += @('device_loss', 'wait_ms 500') }
    if ($Capture) {
        if (Test-Path -LiteralPath $bmp) { Clear-Content -LiteralPath $bmp }
        $steps += "capture_frame $bmp"
    }
    $steps += 'quit'
    $steps | Set-Content -LiteralPath $script -Encoding ASCII
    if (Test-Path -LiteralPath $diag) { Clear-Content -LiteralPath $diag }
    $shellExe = $psExe
    $child = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$probe`" -Fixture `"$fixture`""
    if ($LogoType) {
        $logo = Join-Path $root 'fastfetch.synthetic-logo.png'
        New-Plot $logo 96 72
        $ffConfig = Join-Path $root 'fastfetch.synthetic.json'
        '{"modules":[{"type":"custom","format":"Synthetic Fastfetch fixture"}]}' |
            Set-Content -LiteralPath $ffConfig -Encoding ASCII
        $child += " -LogoType $LogoType -Logo `"$logo`" -FastfetchConfig `"$ffConfig`""
        if ($Name.EndsWith('_cmd')) {
            $shellExe = (Get-Command cmd.exe).Source
            $ff = (Get-Command fastfetch).Source
            $batch = Join-Path $root "$Name.cmd"
            $logoWidth = if ($Name.Contains('_split_')) { 10 } else { 32 }
            $logoHeight = if ($Name.Contains('_split_')) { 7 } else { 12 }
            $run = '"{0}" --config "{1}" --logo "{2}" --logo-type {3} --pipe false --logo-width {4} --logo-height {5} --logo-cache false --show-errors' -f $ff, $ffConfig, $logo, $LogoType, $logoWidth, $logoHeight
            $repetitions = if ($Name.Contains('_repeat_')) { 2 } else { 1 }
            @('@echo off', 'prompt $G') + (@($run) * $repetitions) + @("echo $mark") |
                Set-Content -LiteralPath $batch -Encoding ASCII
            $child = '/d /q /k call "{0}"' -f $batch
        } elseif ($Name.EndsWith('_powershell')) {
            $ff = (Get-Command fastfetch).Source
            $nativeScript = Join-Path $root "$Name.native.ps1"
            $run = '& "{0}" --config "{1}" --logo "{2}" --logo-type {3} --pipe false --logo-width 32 --logo-height 12 --logo-cache false --show-errors' -f $ff, $ffConfig, $logo, $LogoType
            @($run, "Write-Output '$mark'", 'Start-Sleep -Seconds 25') |
                Set-Content -LiteralPath $nativeScript -Encoding UTF8
            $child = '-NoProfile -NoLogo -ExecutionPolicy Bypass -File "{0}"' -f $nativeScript
        } elseif ($Name.EndsWith('_gitbash')) {
            $gitPath = (Get-Command git).Source
            $shellExe = Join-Path (Split-Path (Split-Path $gitPath)) 'bin/bash.exe'
            if (-not (Test-Path -LiteralPath $shellExe)) { throw 'Existing Git Bash executable unavailable' }
            $ff = Quote-Sh ((Get-Command fastfetch).Source.Replace('\', '/'))
            $conf = Quote-Sh ($ffConfig.Replace('\', '/'))
            $picture = Quote-Sh ($logo.Replace('\', '/'))
            $sh = Join-Path $root "$Name.sh"
            $run = "$ff --config $conf --logo $picture --logo-type $LogoType --pipe false --logo-width 32 --logo-height 12 --logo-cache false --show-errors"
            [IO.File]::WriteAllText($sh, ($run + [char]10 + "echo $mark" + [char]10 + 'sleep 25' + [char]10))
            $child = '--noprofile --norc "{0}"' -f $sh.Replace('\', '/')
        }
    }
    $argsLine = Format-WinArgs @('--config', $config, '--conpty', $Backend, '--shell', $shellExe,
        '--shell-args', $child, '--test-script', $script, '--diag-out', $diag, '--opaque-fallback',
        '--x', '140', '--y', '100', '--width', '800', '--height', '660')
    $stderr = Join-Path $root "$Name.stderr"
    $launchArgs = @{
        FilePath = $exePath
        WorkingDirectory = Split-Path $exePath
        ArgumentList = $argsLine
        PassThru = $true
    }
    if ($Hidden) {
        $launchArgs.ArgumentList = '--test-hidden ' + $argsLine
        $launchArgs.WindowStyle = 'Hidden'
    }
    if (-not $directShell) { $launchArgs.RedirectStandardError = $stderr }
    $process = Start-Process @launchArgs
    $null = $process.Handle
    try {
        $timeout = if ($Name -eq 'preview_endurance') { 110000 } else { 20000 }
        if (-not $process.WaitForExit($timeout)) { throw "$Name timed out" }
        if ($process.ExitCode -ne 0) {
            $detail = if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Raw } else { '' }
            throw "$Name exit=$($process.ExitCode) $detail"
        }
        $report = Get-Content -LiteralPath $diag -Raw | ConvertFrom-Json
        $stats = $report.graphics
        $runtimeExpected = $Enabled -and -not $Production -and $Name -notin @('candidate_invalid_config','transaction_disable','recovery_disable')
        $gpuExpected = $Placements -gt 0 -and $Name -notin @('inbox_gpu_limit','preview_fresh_gpu_limit','recovery_shutdown')
        if ($stats.compile_available -eq [bool]$Production -or
            $stats.runtime_enabled -ne $runtimeExpected -or $stats.total_images -ne $Images -or
            $stats.total_placements -ne $Placements -or
            ($Name -ne 'preview_history_clear' -and (([int64]$stats.process_gpu_bytes -gt 0) -ne $gpuExpected)) -or
            ($DeviceLoss -and $stats.devloss_recoveries -ne 1) -or
            ($Name -eq 'preview_endurance' -and $stats.devloss_recoveries -ne 4)) {
            throw "$Name unexpected diagnostics $($stats | ConvertTo-Json -Compress)"
        }
        if ($Name -eq 'preview_history_clear' -and $stats.process_gpu_bytes -gt 1239800) {
            throw "$Name retained more than the original three textures"
        }
        if ($Name -eq 'preview_media_rejected' -and ($stats.rejected_commands -lt 3 -or $stats.decode_failures -ne 0)) {
            throw "$Name unsupported media reached decode or lacked a rejection record"
        }
        if ($Name -in @('inbox_cpu_limit', 'inbox_gpu_limit', 'preview_fresh_gpu_limit') -and $stats.exhaustion_denials -eq 0) {
            throw "$Name did not record budget exhaustion"
        }
        if ($Name -in @('preview_shared_texture', 'preview_delete_one_placement') -and
            $stats.process_gpu_bytes -ne (41 * 27 * 4)) {
            throw "$Name did not retain exactly one shared RGBA texture"
        }
        if ($Name -eq 'preview_size_query') {
            $response = [IO.File]::ReadAllText("$fixture.reply")
            $height = $report.rows * $report.cell_h
            $width = $report.cols * $report.cell_w
            if (-not $response.Contains("$esc[4;$height;$($width)t")) { throw "$Name reported the wrong pane geometry" }
        }
        if ($checkFirstRow) {
            $lines = @(Get-Content -LiteralPath $placementSnapshot)
            $header = [Array]::IndexOf($lines, '---TEXT---')
            $expected = if ($Name -eq 'inbox_iterm_cursor') { (' ' * 5) + $mark } else { (' ' * 36) + 'Synthetic Fastfetch fixture' }
            if ($header -lt 0 -or $lines[$header + 1].TrimEnd() -cne $expected) {
                throw "$Name text did not land at the expected first-row column"
            }
        }
        if ($Capture) {
            $captured = [Drawing.Bitmap]::FromFile($bmp)
            try {
                $captured.Save((Join-Path $root "$Name.png"), [Drawing.Imaging.ImageFormat]::Png)
            } finally { $captured.Dispose() }
        }
        Write-Output "[PASS] $Name frames=$($report.frames_presented) images=$($stats.total_images) placements=$($stats.total_placements) gpu=$($stats.process_gpu_bytes) recoveries=$($stats.devloss_recoveries)"
    } finally {
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
    }
}

if ($Production) {
    $blocked = $kitty + $inline + "${esc}_Ga=T,i=7,s=1,v=1;!!!!$st${esc}c" + $kitty
    Run-Scenario 'production_config_cannot_enable' 'preview' $true $blocked 0 0 $false '' @('exec_action reload_config')
    return
}

if ($Transactions) {
    $image = "${esc}_Ga=T,i=7,p=4,s=1,v=1,q=2,C=1;/4AAQA==$st"
    Run-Scenario 'transaction_commit' 'preview' $true $image 1 1 $false '' @('test_kitty_batch 0', 'test_kitty_release')
    Run-Scenario 'transaction_texture' 'preview' $true $image 1 1 $false '' @('test_kitty_batch 1', 'test_kitty_release')
    Run-Scenario 'transaction_view' 'preview' $true $image 1 1 $false '' @('test_kitty_batch 2', 'test_kitty_release')
    Run-Scenario 'transaction_disable' 'preview' $true $image 0 0 $false '' @('test_kitty_batch 3', 'test_kitty_release_minimized')
    Run-Scenario 'transaction_concurrent' 'preview' $true $image 3 3 $false '' @(
        'test_kitty_batch 0', 'new_tab_profile cmd', 'wait_text_strict P5_READY 12000', 'test_kitty_batch 1',
        'test_kitty_release', 'wait_text_strict P5_DONE_FAIL 12000', 'new_tab_profile cmd', 'wait_text_strict P5_READY 12000',
        'test_kitty_batch 0', 'test_kitty_release', 'wait_text_strict P5_DONE_OK 12000', 'exec_action select_tab_1',
        'test_kitty_release', 'wait_text_strict P5_DONE_OK 12000')
    Run-Scenario 'transaction_shutdown' 'preview' $true '' 0 0 $false '' @(
        'test_kitty_flood_start', 'wait_text_strict P5_FLOOD 12000', 'test_kitty_flood_full')
    Run-Scenario 'transaction_close' 'preview' $true '' 0 0 $false '' @(
        'test_kitty_flood_start', 'wait_text_strict P5_FLOOD 12000', 'test_kitty_flood_full', 'new_tab_profile cmd',
        'wait_text_strict P5_READY 12000', 'exec_action select_tab_1', 'exec_action close_tab', 'wait_text_strict P5_READY 12000')
    return
}

if ($Recovery) {
    # Commit a transmit-only replacement before the injected device loss.
    # The ordinary marker wait allows the UI to settle it before test setup.
    $kitty += New-Kitty 'a=t,q=2,f=24,s=41,v=27,i=1' $rgb
    foreach ($stage in @(1,2,3,4,8)) {
        Run-Scenario "recovery_stage_$stage" 'preview' $true $kitty 3 3 $false '' @(
            "test_recovery $stage", 'wait_ms 1800', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000')
    }
    Run-Scenario 'recovery_shutdown' 'preview' $true $kitty 3 3 $false '' @('test_recovery 3')
    Run-Scenario 'recovery_repeated' 'preview' $true $kitty 3 3 $false '' @(
        'test_recovery 7', 'wait_ms 4500', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000')
    Run-Scenario 'recovery_panes' 'preview' $true $kitty 6 6 $false '' @(
        'split_v_profile cmd', 'wait_text_strict P5_DONE 12000',
        'test_recovery 3', 'wait_ms 1800', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000')
    Run-Scenario 'recovery_hidden' 'preview' $true $kitty 6 6 $false '' @(
        'new_tab_profile cmd', 'wait_text_strict P5_DONE 12000',
        'test_recovery 4', 'wait_ms 1800', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000',
        'exec_action select_tab_1', 'wait_text_strict P5_RECOVERED 12000')
    Run-Scenario 'recovery_minimized' 'preview' $true $kitty 3 3 $false '' @(
        'test_recovery 5', 'wait_ms 1800', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000', 'wait_ms 500')
    Run-Scenario 'recovery_occluded' 'preview' $true $kitty 3 3 $false '' @(
        'test_recovery 9', 'wait_ms 1800', 'test_recovery 0', 'wait_text_strict P5_RECOVERED 12000')
    Run-Scenario 'recovery_disable' 'preview' $true $kitty 0 0 $false '' @(
        'test_recovery 10', 'wait_ms 1800', 'test_recovery 6', 'wait_text_strict P5_RECOVERED 12000')
    Run-Scenario 'recovery_close_session' 'preview' $true $kitty 3 3 $false '' @(
        'new_tab_profile cmd', 'wait_text_strict P5_DONE 12000', 'test_recovery 3',
        'exec_action close_tab', 'wait_ms 1800', 'test_recovery 6', 'wait_text_strict P5_RECOVERED 12000')
    return
}

Run-Scenario 'inbox_png' 'inbox' $true $inline 1 1 $false
Run-Scenario 'inbox_iterm_cursor' 'inbox' $true ($inline + "$esc[5C") 1 1 $false
Run-Scenario 'inbox_gpu_rollback' 'inbox' $true $inline 1 1 $false '' @(
    'test_image_texture_failure', 'test_image_view_failure')
Run-Scenario 'inbox_cpu_limit' 'inbox' $true $inline 0 0 $false
Run-Scenario 'inbox_gpu_limit' 'inbox' $true $inline 1 1 $false
Run-Scenario 'candidate_invalid_config' 'inbox' $true $inline 0 0 $false
Run-Scenario 'candidate_runtime_default' 'preview' $false ($kitty + $inline) 0 0 $false
Run-Scenario 'preview_kitty' 'preview' $true $kitty 3 3 $true
Run-Scenario 'preview_replacement_rollback' 'preview' $true $kitty 3 3 $false '' @(
    'test_replacement_texture_failure', 'test_replacement_view_failure')
Run-Scenario 'preview_restoration_rollback' 'preview' $true $kitty 3 3 $true '' @(
    'test_restoration_texture_failure', 'test_restoration_view_failure')
Run-Scenario 'preview_disabled' 'preview' $false $kitty 0 0 $false
Run-Scenario 'preview_delete' 'preview' $true ($kitty + "$($esc)_Ga=d,d=A,q=2$st") 0 0 $false
$shared = (New-Kitty 'a=t,q=2,f=24,s=41,v=27,i=9' $rgb) +
    "$($esc)_Ga=p,q=2,i=9,p=4,c=8,r=3,C=1$st" + "$esc[6;14H" +
    "$($esc)_Ga=p,q=2,i=9,p=5,x=4,y=3,w=17,h=12,c=10,r=5,C=1$st" + "$esc[14;1H"
Run-Scenario 'preview_shared_texture' 'preview' $true $shared 1 2 $false
$deletePlacement = "$($esc)_Ga=d,d=I,i=9,p=4,q=2$st"
Run-Scenario 'preview_delete_one_placement' 'preview' $true ($shared + $deletePlacement) 1 1 $false
Run-Scenario 'preview_delete_shared_image' 'preview' $true ($shared + $deletePlacement + "$($esc)_Ga=d,d=I,i=9,q=2$st") 0 0 $false
Run-Scenario 'preview_query' 'preview' $true "$($esc)_Ga=q,t=d,f=24,s=1,v=1,i=31;AAAA$st" 0 0 $false
Run-Scenario 'preview_size_query' 'preview' $true "$esc[14t" 0 0 $false
Run-Scenario 'preview_fresh_gpu_limit' 'preview' $true (New-Kitty 'a=T,i=41,p=4,f=100,c=8,r=5,C=1' $png) 1 1 $false
Run-Scenario 'preview_media_rejected' 'preview' $true (
    "$($esc)_Ga=T,t=f,i=12,q=2;bm9uZXhpc3RlbnQ=$st" +
    "$($esc)_Ga=T,t=t,i=14,q=2;bm9uZXhpc3RlbnQ=$st" +
    "$($esc)_Ga=T,t=s,i=15,q=2;bm9uZXhpc3RlbnQ=$st" +
    "$esc]1337;File=inline=0;name=bm9uZXhpc3RlbnQ=:AAAA$st") 0 0 $false
$encoded = [Convert]::ToBase64String($png)
$multipart = "$esc]1337;MultipartFile=inline=1;width=32;height=16$st" +
    "$esc]1337;FilePart=$($encoded.Substring(0, 4096))$st" +
    "$esc]1337;FilePart=$($encoded.Substring(4096))$st" + "$esc]1337;FileEnd$st"
Run-Scenario 'inbox_multipart' 'inbox' $true $multipart 1 1 $false
$sized = "$esc[2;8H$esc]1337;File=inline=1;width=72px;height=5;preserveAspectRatio=0:$encoded$([char]7)" +
    "$esc[9;33H$esc]1337;File=inline=1;width=24%;height=auto:$encoded$st" +
    "$esc[17;73H$esc]1337;File=inline=1;width=auto;height=80px:$encoded$st" + "$esc[24;1H"
Run-Scenario 'inbox_iterm_sizing' 'inbox' $true $sized 3 3 $false
Run-Scenario 'preview_split' 'preview' $true $kitty 6 6 $true '' @(
    'exec_action split_vertical', "wait_text_strict $mark 12000", 'wait_ms 600')
Run-Scenario 'preview_hidden' 'preview' $true $kitty 6 6 $true '' @(
    'new_tab_profile cmd', "wait_text_strict $mark 12000", 'exec_action select_tab_1', 'wait_ms 500')
Run-Scenario 'preview_close_pane' 'preview' $true $kitty 3 3 $false '' @(
    'exec_action split_vertical', "wait_text_strict $mark 12000", 'exec_action close_pane', 'wait_ms 400')
Run-Scenario 'preview_replace' 'preview' $true ($kitty * 45) 3 3 $false
Run-Scenario 'preview_mutations' 'preview' $true ($kitty + "$esc[5;25r$esc[9;1H$esc[2L$esc[1M$esc[2S$esc[1T$esc[r$esc[20;1H$esc[K") 3 3 $false
Run-Scenario 'preview_history_clear' 'preview' $true ($kitty + "$esc[31;1H" + (([string][char]13 + [char]10) * 50) + "$esc[3J") 3 0 $false
Run-Scenario 'preview_ris' 'preview' $true ($kitty + "$esc" + 'c') 0 0 $false
Run-Scenario 'preview_sustained' 'preview' $true (($kitty + "`r`nordinary text during image traffic`r`n") * 100) 3 3 $false
Run-Scenario 'preview_scrolled' 'preview' $true ($kitty + "$esc[31;1H" + (([string][char]13 + [char]10) * 8)) 3 3 $false
Run-Scenario 'preview_scroll_restored' 'preview' $true ($kitty + "$esc[31;1H" + (([string][char]13 + [char]10) * 8)) 3 3 $false '' @(
    'exec_action scroll_top', 'wait_ms 400')
Run-Scenario 'preview_search' 'preview' $true $kitty 3 3 $false '' @('search_open', 'search_type P5_DONE', 'wait_ms 400')
Run-Scenario 'preview_fullscreen' 'preview' $true $kitty 3 3 $false '' @('exec_action toggle_fullscreen', 'wait_ms 400')
if ('scientific_grid' -like $Scenario) {
    $kind = @('line','scatter','histogram','heatmap','confusion','mask')
    $plots = for ($i = 0; $i -lt $kind.Count; $i++) {
        $fixture = Join-Path $root ("plot-{0}.png" -f $kind[$i])
        $width = @(640,800,1280)[$i % 3]
        $height = @(480,600,720)[$i % 3]
        New-Plot $fixture $width $height $kind[$i]
        $row = 1 + 13 * [int][Math]::Floor($i / 3)
        $col = 1 + 28 * ($i % 3)
        $header = "a=T,q=2,f=100,i=$($i+1),c=25,r=10,C=1"
        "$esc[$row;$($col)H" + (New-Kitty $header ([IO.File]::ReadAllBytes($fixture)))
    }
    Run-Scenario 'scientific_grid' 'preview' $true (($plots -join '') + "$esc[29;1H") 6 6 $false
}
if ($Fastfetch) {
    Run-Scenario 'fastfetch_iterm_cmd' 'inbox' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_iterm_preview_cmd' 'preview' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_iterm_powershell' 'inbox' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_iterm_gitbash' 'inbox' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_kitty_cmd' 'preview' $true '' 1 1 $false 'kitty'
    Run-Scenario 'fastfetch_kitty_repeat_cmd' 'preview' $true '' 2 2 $false 'kitty'
    Run-Scenario 'fastfetch_kitty_split_cmd' 'preview' $true '' 2 2 $false 'kitty' @(
        'exec_action split_vertical', "wait_text_strict $mark 12000", 'wait_ms 500')
    Run-Scenario 'fastfetch_kitty_powershell' 'preview' $true '' 1 1 $false 'kitty'
    Run-Scenario 'fastfetch_kitty_gitbash' 'preview' $true '' 1 1 $false 'kitty'
    Run-Scenario 'fastfetch_iterm' 'inbox' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_iterm_preview' 'preview' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_kitty' 'preview' $true '' 1 1 $false 'kitty'
    Run-Scenario 'fastfetch_auto' 'preview' $true '' 0 0 $false 'auto'
}
if ($FastfetchReplay) {
    Run-Scenario 'fastfetch_iterm_replay' 'inbox' $true '' 1 1 $false 'iterm'
    Run-Scenario 'fastfetch_kitty_replay' 'preview' $true '' 1 1 $false 'kitty'
}
if ($Scale) {
    foreach ($count in @(1, 2, 4, 8)) {
        $steps = for ($i = 1; $i -lt $count; $i++) {
            'new_tab_profile cmd'
            "wait_text_strict $mark 12000"
        }
        Run-Scenario "scale_$count" 'preview' $true $kitty ($count * 3) ($count * 3) $true '' $steps
    }
}
if ($Endurance) {
    $steps = for ($i = 1; $i -le 40; $i++) {
        'exec_action split_vertical'
        "wait_text_strict $mark 8000"
        'exec_action close_pane'
        if ($i % 10 -eq 0) {
            'device_loss'
            'wait_ms 250'
        }
    }
    Run-Scenario 'preview_endurance' 'preview' $true $kitty 3 3 $false '' $steps
}
