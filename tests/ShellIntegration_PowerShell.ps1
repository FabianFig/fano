$ErrorActionPreference = 'Stop'
Import-Module PSReadLine -ErrorAction Stop
$global:FanoValidationCalls = 0
Set-PSReadLineOption -CommandValidationHandler { param($ast) $global:FanoValidationCalls++ }
$validation = (Get-PSReadLineOption).CommandValidationHandler
$enter = (Get-PSReadLineKeyHandler -Chord Enter).Function
$global:FanoReadLineCalls = 0
$global:FanoTestInput = "Write-Output 'a;b café' ; Write-Output 'second'"
function global:PSConsoleHostReadLine { $global:FanoIncomingStatus = $?; $global:FanoReadLineCalls++; return $global:FanoTestInput }
. (Join-Path $PSScriptRoot '..\shell-integration\powershell\fano.ps1')
Enable-FanoShellIntegration
$installed = (Get-Command PSConsoleHostReadLine).ScriptBlock
Enable-FanoShellIntegration -ReportCommandText
if (-not [object]::ReferenceEquals($installed, (Get-Command PSConsoleHostReadLine).ScriptBlock)) { throw 'Repeated enable stacked readline wrappers' }
if (-not [object]::ReferenceEquals($validation, (Get-PSReadLineOption).CommandValidationHandler)) { throw 'Validation handler was replaced' }
if ((Get-PSReadLineKeyHandler -Chord Enter).Function -ne $enter) { throw 'Enter binding changed' }
function Read-Marker {
    $writer = [IO.StringWriter]::new()
    $original = [Console]::Out
    try {
        [Console]::SetOut($writer)
        $returned = PSConsoleHostReadLine
        if ($returned -cne $global:FanoTestInput) { throw 'Accepted input changed' }
    } finally { [Console]::SetOut($original) }
    return $writer.ToString()
}
$marker = Read-Marker
if ($marker -notmatch "^`e\]133;C;cmdline_url=([^`a]*)`a$") { throw 'Missing accepted-line marker' }
if ([Uri]::UnescapeDataString($Matches[1]) -cne $global:FanoTestInput) { throw 'Whole accepted line encoding changed' }
if ($global:FanoReadLineCalls -ne 1 -or $global:FanoValidationCalls -ne 0) { throw 'Original readline/validation dispatch changed' }
Enable-FanoShellIntegration -ReportCommandText:$false
if ((Read-Marker) -cne "`e]133;C`a") { throw 'Explicit reporting opt-out failed' }
Enable-FanoShellIntegration -ReportCommandText
$global:FanoTestInput = 'x' * 256
if ((Read-Marker) -notmatch 'cmdline_url=') { throw 'Exact 256-byte input was omitted' }
$global:FanoTestInput = 'é' * 129
if ((Read-Marker) -cne "`e]133;C`a") { throw 'Overlong UTF-8 input was reported' }
$global:FanoTestInput = ''
if ((Read-Marker).Length -ne 0) { throw 'Cancelled/empty input emitted an execution marker' }
$global:FanoTestInput = 'Write-Output synthetic'
$writer = [IO.StringWriter]::new()
$original = [Console]::Out
try {
    [Console]::SetOut($writer)
    Write-Error 'Synthetic previous input failure' -ErrorAction SilentlyContinue
    $returned = PSConsoleHostReadLine
} finally { [Console]::SetOut($original) }
if ($global:FanoIncomingStatus -ne $false -or $returned -cne $global:FanoTestInput) { throw 'Original readline incoming status or returned input changed' }
[Console]::WriteLine('FANO_PWSH_ACCEPTED_LINE_OPTIONS_AND_PRIVACY_OK')
