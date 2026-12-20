param(
    [string]$Exe = 'build/debug/bin/fano.exe',
    [string]$OutDir = 'cache/phase6c-qualification'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repoRoot
$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
$outRoot = [IO.Path]::GetFullPath($OutDir)
New-Item -ItemType Directory -Force $outRoot | Out-Null
$runRoot = Join-Path $outRoot ([Guid]::NewGuid().ToString('N'))
$appData = Join-Path $runRoot 'appdata'
$localData = Join-Path $runRoot 'local'
$workspaceRoot = Join-Path $appData 'fano/workspaces'
New-Item -ItemType Directory -Force $appData, $localData | Out-Null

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

function Start-HiddenFano([string[]]$Arguments) {
    $argumentLine = Format-WinArgs $Arguments
    return Start-Process -FilePath $exePath -WorkingDirectory $binDir -ArgumentList $argumentLine -PassThru -WindowStyle Hidden -Environment @{ APPDATA = $appData; LOCALAPPDATA = $localData }
}

function Wait-Exit([Diagnostics.Process]$Process, [int]$TimeoutMs, [string]$Name) {
    if (-not $Process.WaitForExit($TimeoutMs)) {
        Stop-ProcessTree $Process.Id
        throw "[$Name] timed out after ${TimeoutMs}ms"
    }
    if ($Process.ExitCode -ne 0) { throw "[$Name] exited with code $($Process.ExitCode)" }
}

$configPath = Join-Path $runRoot 'phase6.toml'
$config = [IO.File]::ReadAllText((Join-Path $repoRoot 'config/default.toml'))
$config = [regex]::Replace($config, '(?m)^enabled = false # OSC 133 command markers and command navigation$', 'enabled = true # OSC 133 command markers and command navigation', 1)
$config = [regex]::Replace($config, '(?m)^scope = "pane" # "pane", "tab", or "window"$', 'scope = "command" # command-scoped synthetic application fixture', 1)
[IO.File]::WriteAllText($configPath, $config, [Text.UTF8Encoding]::new($false))

# Exercise the manager through the real hidden application message loop. The
# script seam supplies modal confirmations and Unicode text; it never opens a
# native dialog or exposes the test window.
$scriptPath = Join-Path $runRoot 'manager.script'
$initial = Join-Path $runRoot 'manager-initial.txt'
$saved = Join-Path $runRoot 'manager-saved.txt'
$duplicated = Join-Path $runRoot 'manager-duplicated.txt'
$renamed = Join-Path $runRoot 'manager-renamed.txt'
$deleted = Join-Path $runRoot 'manager-deleted.txt'
$history = Join-Path $runRoot 'history.txt'
$historyDetail = Join-Path $runRoot 'history-detail.txt'
$historyOutput = Join-Path $runRoot 'history-output.txt'
$historyCompare = Join-Path $runRoot 'history-compare.txt'
$historyBookmarks = Join-Path $runRoot 'history-bookmarks.txt'
$searchResult = Join-Path $runRoot 'command-search.txt'
$marker = 'FANO_PHASE6_PTY_' + [Guid]::NewGuid().ToString('N').Substring(0, 10)
$pwshLine = 'powershell.exe -NoProfile -Command "$OutputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); [Console]::Write(([char]27)+'']133;D;9''+[char]7+([char]27)+'']133;D;invalid''+[char]7+([char]27)+'']133;A''+[char]7+''prompt''+([char]27)+'']133;B''+([char]27)+'']133;C''+[char]7+''synthetic output 東京''+([char]27)+'']133;D;0''+[char]7+([char]27)+'']133;D;9''+[char]7)"'
$pwshFailureLine = 'powershell.exe -NoProfile -Command "$OutputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); [Console]::Write(([char]27)+'']133;A''+[char]7+''prompt''+([char]27)+'']133;B''+([char]27)+'']133;C''+[char]7+''failure_token Ω''+([char]27)+'']133;D;7''+[char]7)"'
$script = @"
wait_ms 180
type echo $marker
enter
wait_text_strict $marker 8000
type $pwshLine
enter
wait_ms 250
type $pwshFailureLine
enter
wait_ms 900
exec_action open_command_history
snapshot_modal $history
send_hotkey 49 7
snapshot_modal $historyDetail
send_hotkey 50 7
snapshot_modal $historyOutput
send_hotkey 08 0
exec_action mark_history_compare_anchor
send_hotkey 26 0
exec_action compare_command_outputs
snapshot_modal $historyCompare
send_hotkey 1B 0
send_hotkey 1B 0
exec_action bookmark_current_view
exec_action open_command_history
exec_action toggle_history_bookmarks
snapshot_modal $historyBookmarks
modal_close
search_open
search_type failure_token
snapshot_search $searchResult
search_close
workspace_manager_at $workspaceRoot
snapshot_modal $initial
send_hotkey 4E 2
type_ui Build 東京
send_hotkey 0D 0
snapshot_modal $saved
send_hotkey 44 2
send_hotkey 0D 0
snapshot_modal $duplicated
send_hotkey 52 2
send_hotkey 08 2
type_ui Renamed 東京
send_hotkey 0D 0
snapshot_modal $renamed
send_hotkey 55 2
snapshot_modal $renamed
send_hotkey 2E 0
snapshot_modal $deleted
send_hotkey 1B 0
quit
"@
[IO.File]::WriteAllText($scriptPath, $script, [Text.UTF8Encoding]::new($false))
$managerProcess = Start-HiddenFano @('--config', $configPath, '--profile', 'cmd', '--test-script', $scriptPath, '--test-hidden', '--test-confirm-workspaces')
Wait-Exit $managerProcess 30000 'workspace manager and PTY command lifecycle'
$savedText = [IO.File]::ReadAllText($saved)
$duplicateText = [IO.File]::ReadAllText($duplicated)
$renamedText = [IO.File]::ReadAllText($renamed)
$deletedText = [IO.File]::ReadAllText($deleted)
$historyText = [IO.File]::ReadAllText($history)
if (-not $savedText.Contains('Build 東京')) { throw 'Workspace manager did not save and list a Unicode name.' }
if (-not $duplicateText.Contains('Build 東京 copy')) { throw 'Workspace manager duplicate action failed.' }
if (-not $renamedText.Contains('Renamed 東京')) { throw 'Workspace manager rename or update action failed.' }
if (-not $renamedText.Contains('STATUS=Workspace updated')) { throw 'Workspace update did not complete after confirmation.' }
if ($deletedText.Contains('Renamed 東京')) { throw 'Workspace manager delete action failed.' }
if (-not $historyText.Contains('command_history')) { throw 'PTY-produced OSC 133 markers did not create a command history record.' }
if (-not $historyText.Contains('ROWS=2')) { throw 'Successful and unsuccessful PTY command markers were not both retained.' }
if (-not ([IO.File]::ReadAllText($historyDetail)).Contains('Reported status: 7') -or -not ([IO.File]::ReadAllText($historyDetail)).Contains('Command output: available')) { throw 'Unsuccessful shell-reported status or output boundary was not recorded.' }
if (-not ([IO.File]::ReadAllText($historyOutput)).Contains('failure_token Ω')) { throw 'PTY-produced OSC 133 output was not available in command inspection.' }
if (-not ([IO.File]::ReadAllText($historyCompare)).Contains('Command Output Comparison') -or -not ([IO.File]::ReadAllText($historyCompare)).Contains('synthetic output 東京')) { throw 'The application did not compare the two selected command outputs.' }
if (-not ([IO.File]::ReadAllText($historyBookmarks)).Contains('Bookmarks')) { throw 'The application did not show the session bookmark list.' }
$searchText = [IO.File]::ReadAllText($searchResult)
if (-not $searchText.Contains('SCOPE=command') -or -not $searchText.Contains('QUERY=failure_token') -or -not $searchText.Contains('TOTAL=1')) { throw 'Command-scoped search did not isolate the active command output.' }

# Named lookup and CLI listing operate only against this run's isolated APPDATA.
$listed = Start-HiddenFano @('--list-workspaces')
Wait-Exit $listed 10000 'named workspace listing'
$namedScript = Join-Path $runRoot 'named-open.script'
$namedLayout = Join-Path $runRoot 'named-open.layout.txt'
[IO.File]::WriteAllText($namedScript, "wait_ms 250`nsnapshot_layout $namedLayout`nquit`n", [Text.UTF8Encoding]::new($false))
$namedOpen = Start-HiddenFano @('--config', $configPath, '--workspace', 'Build 東京', '--test-script', $namedScript, '--test-hidden')
Wait-Exit $namedOpen 15000 'named workspace opening'
if (-not ([IO.File]::ReadAllText($namedLayout)).Contains('TABS=1 SESSIONS=1')) { throw 'Named workspace lookup did not restore one fresh session.' }

# Validate declarative multi-window input without launching shells, then restore
# it in a hidden root process and verify sibling Fano processes are created.
$multi = Join-Path $runRoot 'multi.toml'
$multiScript = Join-Path $runRoot 'multi.script'
$multiLayout = Join-Path $runRoot 'multi.layout.txt'
$multiSource = @'
[workspace]
version = 1
name = "Four window fixture"

[[windows]]
width = 1080
height = 660
maximized = false

[[windows]]
width = 1200
height = 760
maximized = false

[[windows]]
width = 960
height = 640
maximized = false

[[windows]]
width = 1320
height = 840
maximized = false

[[tabs]]
window = 0
root = 0
focused_pane = 1
label = "Nested layout"

[[tabs]]
window = 1
root = 3
focused_pane = 2
label = "Window two"

[[tabs]]
window = 2
root = 4
focused_pane = 3
label = "Window three"

[[tabs]]
window = 3
root = 5
focused_pane = 4
label = "Window four"

[[panes]]
tab = 0
profile = "cmd"
cwd = ""

[[panes]]
tab = 0
profile = "cmd"
cwd = ""

[[panes]]
tab = 1
profile = "cmd"
cwd = ""

[[panes]]
tab = 2
profile = "cmd"
cwd = ""

[[panes]]
tab = 3
profile = "cmd"
cwd = ""

[[nodes]]
tab = 0
kind = "split"
axis = "vertical"
ratio = 0.62
first = 1
second = 2

[[nodes]]
tab = 0
kind = "leaf"
pane = 0

[[nodes]]
tab = 0
kind = "leaf"
pane = 1

[[nodes]]
tab = 1
kind = "leaf"
pane = 2

[[nodes]]
tab = 2
kind = "leaf"
pane = 3

[[nodes]]
tab = 3
kind = "leaf"
pane = 4

[selection]
window = 0
tab = 0
'@
[IO.File]::WriteAllText($multi, $multiSource, [Text.UTF8Encoding]::new($false))
# Profile validation must fail before App creation and before any sibling
# process or PTY is launched.
$badProfile = Join-Path $runRoot 'bad-profile.toml'
$badProfileText = $multiSource.Replace('profile = "cmd"', 'profile = "phase6-missing-profile"')
[IO.File]::WriteAllText($badProfile, $badProfileText, [Text.UTF8Encoding]::new($false))
$badLaunch = Start-HiddenFano @('--config', $configPath, '--workspace', $badProfile, '--test-hidden')
if (-not $badLaunch.WaitForExit(10000)) { Stop-ProcessTree $badLaunch.Id; throw 'Missing-profile preflight timed out.' }
if ($badLaunch.ExitCode -eq 0) { throw 'Missing-profile workspace unexpectedly launched.' }
$missingDirectory = Join-Path $runRoot 'not-created-working-directory'
$tomlDirectory = $missingDirectory.Replace('\', '\\')
$badDirectory = Join-Path $runRoot 'bad-directory.toml'
$badDirectoryText = $multiSource.Replace('cwd = ""', 'cwd = "' + $tomlDirectory + '"')
[IO.File]::WriteAllText($badDirectory, $badDirectoryText, [Text.UTF8Encoding]::new($false))
$badDirectoryLaunch = Start-HiddenFano @('--config', $configPath, '--workspace', $badDirectory, '--test-hidden')
if (-not $badDirectoryLaunch.WaitForExit(10000)) { Stop-ProcessTree $badDirectoryLaunch.Id; throw 'Invalid-directory preflight timed out.' }
if ($badDirectoryLaunch.ExitCode -eq 0) { throw 'Workspace with an unavailable directory unexpectedly launched.' }
$validate = Start-HiddenFano @('--validate-workspace', $multi)
Wait-Exit $validate 10000 'workspace validation'
$script2 = @"
wait_ms 2500
snapshot_layout $multiLayout
quit
"@
[IO.File]::WriteAllText($multiScript, $script2, [Text.UTF8Encoding]::new($false))
$rootProcess = Start-HiddenFano @('--config', $configPath, '--workspace', $multi, '--test-script', $multiScript, '--test-hidden')
$childPids = [System.Collections.Generic.List[int]]::new()
$deadline = [DateTime]::UtcNow.AddSeconds(8)
while ([DateTime]::UtcNow -lt $deadline -and $childPids.Count -eq 0) {
    foreach ($p in Get-CimInstance Win32_Process -Filter "ParentProcessId=$($rootProcess.Id)" | Where-Object { $_.ExecutablePath -eq $exePath }) {
        if ([int]$p.ParentProcessId -eq $rootProcess.Id) { $childPids.Add([int]$p.ProcessId) }
    }
    if ($childPids.Count -eq 0) { Start-Sleep -Milliseconds 100 }
}
if ($childPids.Count -eq 0) {
    Stop-ProcessTree $rootProcess.Id
    throw 'Multi-window restore did not create its sibling Fano process.'
}
# Terminate the projected window while its parent is still alive so cleanup can
# reliably follow the process tree. The root test window then exits normally.
Start-Sleep -Milliseconds 800
foreach ($childPid in $childPids) {
    $child = Get-CimInstance Win32_Process -Filter "ProcessId=$childPid"
    if ($null -eq $child -or $child.CommandLine -notmatch '--workspace-window [123]') { throw 'A sibling window process did not receive its stable workspace window index.' }
    $shell = Get-CimInstance Win32_Process -Filter "ParentProcessId=$childPid AND Name='cmd.exe'"
    if ($null -eq $shell) { throw 'A restored sibling did not launch its fresh cmd profile session.' }
}
foreach ($childPid in $childPids) { Stop-ProcessTree $childPid }
if (-not $rootProcess.WaitForExit(12000)) { Stop-ProcessTree $rootProcess.Id; throw 'Multi-window root timed out.' }
if ($rootProcess.ExitCode -ne 0) { throw "Multi-window root exited with code $($rootProcess.ExitCode)." }
$remainingChildren = @($childPids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
if ($remainingChildren.Count -gt 0) { throw "Multi-window test left child processes: $($remainingChildren -join ',')." }
$layoutText = [IO.File]::ReadAllText($multiLayout)
if (-not $layoutText.Contains('TABS=1 SESSIONS=2') -or -not $layoutText.Contains('panes=2')) { throw 'Selected projected window did not restore its nested layout into fresh sessions.' }

foreach ($fixture in @('development-split.toml', 'phase6-four-window.toml')) {
    $fixturePath = Join-Path $repoRoot ('examples/workspaces/' + $fixture)
    $fixtureValidation = Start-HiddenFano @('--validate-workspace', $fixturePath)
    Wait-Exit $fixtureValidation 10000 "workspace example $fixture"
}
$maxWorkspaceBytes = 128 * 1024
$baseWorkspaceText = $multiSource
$baseWorkspaceLength = [Text.Encoding]::UTF8.GetByteCount($baseWorkspaceText)
if ($baseWorkspaceLength -ge $maxWorkspaceBytes) { throw 'Multi-window fixture unexpectedly exceeds the workspace byte limit.' }
$exactWorkspaceText = $baseWorkspaceText + [string]::new([char]35, $maxWorkspaceBytes - $baseWorkspaceLength)
$exactWorkspacePath = Join-Path $runRoot 'exact-limit.toml'
[IO.File]::WriteAllText($exactWorkspacePath, $exactWorkspaceText, [Text.UTF8Encoding]::new($false))
$exactWorkspaceValidation = Start-HiddenFano @('--validate-workspace', $exactWorkspacePath)
Wait-Exit $exactWorkspaceValidation 10000 'exact workspace file-size limit'
$oversizedWorkspacePath = Join-Path $runRoot 'over-limit.toml'
[IO.File]::WriteAllText($oversizedWorkspacePath, $exactWorkspaceText + '#', [Text.UTF8Encoding]::new($false))
$oversizedWorkspaceValidation = Start-HiddenFano @('--validate-workspace', $oversizedWorkspacePath)
if (-not $oversizedWorkspaceValidation.WaitForExit(10000)) { Stop-ProcessTree $oversizedWorkspaceValidation.Id; throw 'Oversized workspace validation timed out.' }
if ($oversizedWorkspaceValidation.ExitCode -eq 0) { throw 'Workspace larger than 128 KiB unexpectedly passed validation.' }

Write-Output 'PHASE6_WORKSPACE_MANAGER_PTY PASS'
Write-Output 'PHASE6_MULTI_WINDOW_RESTORE PASS'
Write-Output 'PHASE6_WORKSPACE_LIMITS PASS'
Write-Output "Isolated fixtures: $runRoot"
