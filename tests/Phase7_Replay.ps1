param(
    [string]$Exe = 'cache/phase7-dev/ordinary/Debug/bin/fano.exe',
    [string]$OutDir = 'cache/phase7-dev/replay-cli'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repo
$exePath = (Resolve-Path -LiteralPath $Exe).Path
$root = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $root | Out-Null
$file = Join-Path $root 'synthetic.fanocap'
$stream = [IO.File]::Create($file)
$writer = [IO.BinaryWriter]::new($stream)
try {
    $writer.Write([Text.Encoding]::ASCII.GetBytes('FANOCAP1'))
    $writer.Write([uint16]1)
    $writer.Write([uint16]0)
    $writer.Write([uint64]17)
    $writer.Write([uint64]10000000)
    $writer.Write([uint32]2)
    $writer.Write([uint32]34)
    $writer.Write([uint16]40)
    $writer.Write([uint16]8)
    $writer.Write([uint64]0)
    $writer.Write([uint32]5)
    $writer.Write([Text.Encoding]::ASCII.GetBytes('hello'))
    $writer.Write([uint64]100)
    $writer.Write([uint32]5)
    $writer.Write([Text.Encoding]::ASCII.GetBytes('world'))
} finally { $writer.Dispose() }

function Invoke-Replay([string[]]$Arguments, [string]$Label) {
    $line = ($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"','\"') + '"' } else { $_ } }) -join ' '
    $stdout = Join-Path $root "$Label.stdout"
    $stderr = Join-Path $root "$Label.stderr"
    $process = Start-Process -FilePath $exePath -ArgumentList $line -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    return [pscustomobject]@{ Code=$process.ExitCode; Out=(Get-Content $stdout -Raw); Err=(Get-Content $stderr -Raw) }
}

$all = Invoke-Replay -Arguments @('--replay-capture',$file) -Label 'all'
$one = Invoke-Replay -Arguments @('--replay-capture',$file,'--replay-steps','1') -Label 'one'
$bad = Join-Path $root 'bad-version.fanocap'
[IO.File]::WriteAllBytes($bad,[IO.File]::ReadAllBytes($file))
$bytes = [IO.File]::ReadAllBytes($bad)
$bytes[8] = 2
[IO.File]::WriteAllBytes($bad,$bytes)
$invalid = Invoke-Replay -Arguments @('--replay-capture',$bad) -Label 'invalid'
if ($all.Code -ne 0 -or -not $all.Out.Contains('records=2/2 cursor=10,0') -or
    $one.Code -ne 0 -or -not $one.Out.Contains('records=1/2 cursor=5,0') -or
    $invalid.Code -eq 0 -or -not $invalid.Err.Contains('UnsupportedVersion')) {
    throw "Replay CLI mismatch: all=$($all.Code) one=$($one.Code) invalid=$($invalid.Code)"
}
Write-Output 'PHASE7_REPLAY_HEADLESS PASS'
