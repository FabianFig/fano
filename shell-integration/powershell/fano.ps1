# Optional, current-shell integration. Dot-source this file, then call
# Enable-FanoShellIntegration after enabling the Fano config option.
function Enable-FanoShellIntegration {
    param([switch]$ReportCommandText)

    if (-not (Get-Module PSReadLine)) {
        Write-Warning 'Fano PowerShell integration requires PSReadLine; no hooks were changed.'
        return
    }
    $global:__FanoReportCommandText = $ReportCommandText.IsPresent
    if ($global:__FanoIntegrationEnabled) {
        if (-not $global:__FanoReadLineOriginal) {
            Write-Warning 'An older Fano hook is installed. Start a fresh PowerShell shell and source the updated hook.'
        }
        return
    }
    $readLine = Get-Command PSConsoleHostReadLine -CommandType Function -ErrorAction SilentlyContinue
    if (-not $readLine) {
        Write-Warning 'Fano requires PSConsoleHostReadLine; no hooks were changed.'
        return
    }
    $global:__FanoPromptOriginal = (Get-Command prompt -CommandType Function -ErrorAction SilentlyContinue).ScriptBlock
    $global:__FanoReadLineOriginal = $readLine.ScriptBlock
    function global:PSConsoleHostReadLine {
        # Invoke first, preserving the original function's incoming $? and
        # all PSReadLine keybindings/validation. Report only accepted input,
        # once per complete line, rather than once per validated CommandAst.
        $commandText = & $global:__FanoReadLineOriginal
        if ([string]::IsNullOrWhiteSpace($commandText)) { return $commandText }
        $marker = "$([char]27)]133;C"
        if ($global:__FanoReportCommandText) {
            if ([System.Text.Encoding]::UTF8.GetByteCount($commandText) -le 256) {
                try {
                    $encoded = [Uri]::EscapeDataString($commandText)
                    $marker += ";cmdline_url=$encoded"
                } catch {
                    # Preserve execution markers if text cannot be encoded.
                }
            }
        }
        [Console]::Write("$marker$([char]7)")
        return $commandText
    }
    function global:prompt {
        $ok = $?
        # This is the PowerShell input's success/failure, not a native exit
        # code. LASTEXITCODE can belong to an earlier command or pipeline.
        $code = if ($ok) { 0 } else { 1 }
        $location = Get-Location
        if ($location.Provider.Name -eq 'FileSystem') {
            $cwdUri = [Uri]::new($location.ProviderPath).AbsoluteUri
            [Console]::Write("$([char]27)]7;$cwdUri$([char]7)")
        }
        [Console]::Write("$([char]27)]133;D;$code$([char]7)$([char]27)]133;A$([char]7)$([char]27)]133;B$([char]7)")
        if ($global:__FanoPromptOriginal) { & $global:__FanoPromptOriginal } else { 'PS> ' }
    }
    $global:__FanoIntegrationEnabled = $true
}
