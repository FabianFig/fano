param(
    [string]$Exe = 'build/release-fast/bin/fano.exe',
    [string]$OutJson = 'cache/phase4a-bench/multisession.json'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $repoRoot

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
$outDir = Split-Path -Parent $OutJson
New-Item -ItemType Directory -Force $outDir | Out-Null
$outWork = (Resolve-Path $outDir).Path
$rawDir = Join-Path $outWork 'raw'
New-Item -ItemType Directory -Force $rawDir | Out-Null
$rawRoot = (Resolve-Path $rawDir).Path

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

function Get-ChildTreeMetrics([int]$RootPid) {
    $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
    $map = @{}
    foreach ($p in $all) {
        $ppid = [int]$p.ParentProcessId
        if (-not $map.ContainsKey($ppid)) { $map[$ppid] = [System.Collections.Generic.List[object]]::new() }
        $map[$ppid].Add($p)
    }
    $q = [System.Collections.Generic.Queue[int]]::new()
    if ($map.ContainsKey($RootPid)) {
        foreach ($c in $map[$RootPid]) { $q.Enqueue([int]$c.ProcessId) }
    }
    $descCount = 0
    [uint64]$wsSum = 0
    [uint64]$privSum = 0
    $seen = [System.Collections.Generic.HashSet[int]]::new()
    while ($q.Count -gt 0) {
        $cid = $q.Dequeue()
        if (-not $seen.Add($cid)) { continue }
        $procObj = $all | Where-Object { [int]$_.ProcessId -eq $cid } | Select-Object -First 1
        if ($procObj) {
            $descCount++
            $wsSum += [uint64]$procObj.WorkingSetSize
            $privSum += [uint64]$procObj.PrivatePageCount
        }
        if ($map.ContainsKey($cid)) {
            foreach ($gc in $map[$cid]) { $q.Enqueue([int]$gc.ProcessId) }
        }
    }
    return [ordered]@{
        descendant_count = $descCount
        descendant_private_mib = [Math]::Round($privSum / 1MB, 3)
        descendant_ws_mib = [Math]::Round($wsSum / 1MB, 3)
    }
}

function Get-GpuSample([int]$PidValue) {
    $gpuInfo = Get-CimInstance Win32_PerfRawData_GPUPerformanceCounters_GPUProcessMemory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "pid_${PidValue}_*" } | Select-Object -First 1
    return [ordered]@{
        gpu_dedicated_mib = if ($gpuInfo) { [Math]::Round([uint64]$gpuInfo.DedicatedUsage / 1MB, 3) } else { 0 }
        gpu_shared_mib = if ($gpuInfo) { [Math]::Round([uint64]$gpuInfo.SharedUsage / 1MB, 3) } else { 0 }
    }
}

function Get-AppSample([System.Diagnostics.Process]$Proc, [int]$CpuWindowMs = 0) {
    $logicalCpus = [Environment]::ProcessorCount
    $Proc.Refresh()
    $cpuPct = 0.0
    if ($CpuWindowMs -gt 0) {
        $cpu0 = $Proc.TotalProcessorTime.TotalMilliseconds
        $t0 = Get-Date
        Start-Sleep -Milliseconds $CpuWindowMs
        $Proc.Refresh()
        $cpu1 = $Proc.TotalProcessorTime.TotalMilliseconds
        $elMs = ((Get-Date) - $t0).TotalMilliseconds
        if ($elMs -gt 0) { $cpuPct = [Math]::Round((($cpu1 - $cpu0) / ($elMs * $logicalCpus)) * 100.0, 4) }
    }
    $gpu = Get-GpuSample $Proc.Id
    $tree = Get-ChildTreeMetrics $Proc.Id
    return [ordered]@{
        app_cpu_pct = $cpuPct
        app_private_mib = [Math]::Round($Proc.PrivateMemorySize64 / 1MB, 3)
        app_ws_mib = [Math]::Round($Proc.WorkingSet64 / 1MB, 3)
        app_handles = $Proc.HandleCount
        app_threads = $Proc.Threads.Count
        gpu_dedicated_mib = $gpu.gpu_dedicated_mib
        gpu_shared_mib = $gpu.gpu_shared_mib
        child_tree = $tree
    }
}

function Measure-Arrangement([string]$Label, [string]$Mode, [int]$Count) {
    $script = Join-Path $rawRoot "${Label}.script"
    $diag = Join-Path $rawRoot "${Label}.diag.json"
    if (Test-Path $diag) { Remove-Item $diag -Force }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('wait_ms 500')
    for ($i = 2; $i -le $Count; $i++) {
        if ($Mode -eq 'tabs') {
            [void]$sb.AppendLine('exec_action new_tab')
        } else {
            if (($i % 2) -eq 0) { [void]$sb.AppendLine('exec_action split_vertical') }
            else { [void]$sb.AppendLine('exec_action split_horizontal') }
        }
        [void]$sb.AppendLine('wait_ms 160')
    }
    # Dwell 4s for steady-state measurement
    [void]$sb.AppendLine('wait_ms 5500')
    [void]$sb.AppendLine('quit')
    $sb.ToString() | Set-Content $script -Encoding UTF8

    $swOpen = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--tab-visibility', 'auto', '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit(15000)) {
        # Allow the script's full 5.5s dwell + setup before failing
        if (-not $proc.WaitForExit(15000)) {
            Stop-ProcessTree $proc.Id
            throw "$Label timed out"
        }
    }
    $swOpen.Stop()
    if ($proc.ExitCode -ne 0) { throw "$Label exited with code $($proc.ExitCode)" }
    $j = Get-Content $diag -Raw | ConvertFrom-Json

    # Re-run measurement with steady-state sampling inside the dwell window.
    $swOpen.Restart()
    if (Test-Path $diag) { Remove-Item $diag -Force }
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--tab-visibility', 'auto', '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    $setupSleep = 600 + ($Count - 1) * 180 + 500
    Start-Sleep -Milliseconds $setupSleep
    if ($proc.HasExited) { throw "$Label exited before steady-state sample" }
    $sample = Get-AppSample $proc 3000
    if (-not $proc.WaitForExit(15000)) {
        Stop-ProcessTree $proc.Id
        throw "$Label timed out"
    }
    $swOpen.Stop()
    if ($proc.ExitCode -ne 0) { throw "$Label exited with code $($proc.ExitCode)" }
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $sample = [ordered]@{
        label = $Label
        mode = $Mode
        sessions = $Count
        startup_init_ms = [Math]::Round([double]$j.init_us / 1000.0, 3)
        first_frame_ms = [Math]::Round([double]$j.first_frame_from_entry_us / 1000.0, 3)
        process_wall_ms = [Math]::Round($swOpen.Elapsed.TotalMilliseconds, 3)
        new_session_count = [int]$j.new_session_count
        new_session_attach_avg_us = [Math]::Round([double]$j.new_session_attach_avg_us, 2)
        new_session_attach_max_us = [Math]::Round([double]$j.new_session_attach_max_us, 2)
    } + $sample
    $sample.frames_presented = $j.frames_presented
    $sample.reported_sessions = $j.session_count
    $sample.reported_tabs = $j.tab_count
    $sample.reported_active_panes = $j.active_pane_count
    $sample.raw_diag = "raw/${Label}.diag.json"
    return $sample
}

function Measure-TabSwitchLatency {
    $script = Join-Path $rawRoot 'tab_switch.script'
    $diag = Join-Path $rawRoot 'tab_switch.diag.json'
    if (Test-Path $diag) { Remove-Item $diag -Force }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('wait_ms 450')
    for ($i = 2; $i -le 4; $i++) {
        [void]$sb.AppendLine('exec_action new_tab')
        [void]$sb.AppendLine('wait_ms 140')
    }
    [void]$sb.AppendLine('wait_ms 250')
    for ($cycle = 1; $cycle -le 5; $cycle++) {
        foreach ($t in @(1, 2, 3, 4, 1)) {
            [void]$sb.AppendLine("exec_action select_tab_$t")
            [void]$sb.AppendLine('wait_ms 80')
        }
    }
    [void]$sb.AppendLine('wait_ms 150')
    [void]$sb.AppendLine('quit')
    $sb.ToString() | Set-Content $script -Encoding UTF8

    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--tab-visibility', 'always', '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit(25000)) {
        Stop-ProcessTree $proc.Id
        throw 'tab_switch timed out'
    }
    if ($proc.ExitCode -ne 0) { throw "tab_switch exited with code $($proc.ExitCode)" }
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $preps = @($j.frame_samples | ForEach-Object { [double]$_.prep_us }) | Sort-Object
    $presents = @($j.frame_samples | ForEach-Object { [double]$_.present_us }) | Sort-Object
    if ([int]$j.tab_switch_count -lt 20) { throw "tab_switch recorded only $($j.tab_switch_count) switches (expected >= 20)" }
    return [ordered]@{
        exit_code = $proc.ExitCode
        switches_completed = [int]$j.tab_switch_count
        tab_switch_avg_us = [Math]::Round([double]$j.tab_switch_avg_us, 2)
        tab_switch_max_us = [Math]::Round([double]$j.tab_switch_max_us, 2)
        tab_switch_last_us = [Math]::Round([double]$j.tab_switch_last_us, 2)
        frames_presented = $j.frames_presented
        prep_med_us = if ($preps.Count -gt 0) { [Math]::Round($preps[[int]($preps.Count / 2)], 2) } else { 0 }
        present_med_us = if ($presents.Count -gt 0) { [Math]::Round($presents[[int]($presents.Count / 2)], 2) } else { 0 }
        raw_diag = 'raw/tab_switch.diag.json'
    }
}

function Wait-FlagFile([string]$Path, [int]$TimeoutMs, [System.Diagnostics.Process]$Proc, [string]$Label) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path $Path) -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if ($Proc.HasExited) { throw "[$Label] process exited before flag (code=$($Proc.ExitCode))" }
        Start-Sleep -Milliseconds 40
    }
    if (-not (Test-Path $Path)) { throw "[$Label] timed out waiting for flag" }
}

function Measure-Reclamation {
    $script = Join-Path $rawRoot 'reclamation.script'
    $diag = Join-Path $rawRoot 'reclamation.diag.json'
    $flagTabs = Join-Path $rawRoot 'reclamation_tabs_closed.layout.txt'
    $flagPanes = Join-Path $rawRoot 'reclamation_panes_closed.layout.txt'
    foreach ($f in @($diag, $flagTabs, $flagPanes)) { if (Test-Path $f) { Remove-Item $f -Force } }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('wait_ms 450')
    for ($i = 1; $i -le 7; $i++) { [void]$sb.AppendLine('exec_action new_tab'); [void]$sb.AppendLine('wait_ms 140') }
    [void]$sb.AppendLine('wait_ms 300')
    for ($i = 1; $i -le 7; $i++) { [void]$sb.AppendLine('exec_action close_tab'); [void]$sb.AppendLine('wait_ms 120') }
    [void]$sb.AppendLine('wait_ms 250')
    [void]$sb.AppendLine("snapshot_layout $flagTabs")
    [void]$sb.AppendLine('wait_ms 3500')
    [void]$sb.AppendLine('exec_action split_vertical'); [void]$sb.AppendLine('wait_ms 180')
    [void]$sb.AppendLine('exec_action split_horizontal'); [void]$sb.AppendLine('wait_ms 180')
    [void]$sb.AppendLine('exec_action split_vertical'); [void]$sb.AppendLine('wait_ms 180')
    [void]$sb.AppendLine('exec_action close_pane'); [void]$sb.AppendLine('wait_ms 120')
    [void]$sb.AppendLine('exec_action close_pane'); [void]$sb.AppendLine('wait_ms 120')
    [void]$sb.AppendLine('exec_action close_pane'); [void]$sb.AppendLine('wait_ms 250')
    [void]$sb.AppendLine("snapshot_layout $flagPanes")
    [void]$sb.AppendLine('wait_ms 3500')
    [void]$sb.AppendLine('quit')
    $sb.ToString() | Set-Content $script -Encoding UTF8
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    try {
        Wait-FlagFile $flagTabs 20000 $proc 'reclamation_tabs'
        Start-Sleep -Milliseconds 1200
        $tabsClosed = Get-AppSample $proc 0
        $layoutTabs = Get-Content $flagTabs -Raw
        if (-not ($layoutTabs.Contains('TABS=1 SESSIONS=1'))) { throw "reclamation tabs layout unexpected: $layoutTabs" }
        Wait-FlagFile $flagPanes 20000 $proc 'reclamation_panes'
        Start-Sleep -Milliseconds 1200
        $panesClosed = Get-AppSample $proc 0
        $layoutPanes = Get-Content $flagPanes -Raw
        if (-not ($layoutPanes.Contains('TABS=1 SESSIONS=1')) -or -not ($layoutPanes.Contains('panes=1'))) { throw "reclamation panes layout unexpected: $layoutPanes" }
        if (-not $proc.WaitForExit(15000)) { throw 'reclamation timed out' }
        if ($proc.ExitCode -ne 0) { throw "reclamation exited with code $($proc.ExitCode)" }
        $j = Get-Content $diag -Raw | ConvertFrom-Json
        return [ordered]@{
            after_tabs_closed = $tabsClosed
            after_panes_closed = $panesClosed
            reported_final_tabs = $j.tab_count
            reported_final_sessions = $j.session_count
            reported_final_active_panes = $j.active_pane_count
            raw_diag = 'raw/reclamation.diag.json'
        }
    } finally {
        if (-not $proc.HasExited) { Stop-ProcessTree $proc.Id }
    }
}

function Measure-MultiSessionWorkloads {
    # 1) Tab-switch + concurrent BG flood + resize with 4 panes + session close reclamation
    $script = Join-Path $rawRoot 'multi_work.script'
    $diag = Join-Path $rawRoot 'multi_work.diag.json'
    if (Test-Path $diag) { Remove-Item $diag -Force }
    @"
wait_ms 500
exec_action new_tab
wait_ms 250
type cmd /c "for /l %i in (1,1,5000) do @echo BG_T2_%i_PAYLOAD"
enter
exec_action select_tab_1
wait_ms 100
exec_action split_vertical
wait_ms 250
exec_action split_horizontal
wait_ms 250
exec_action split_vertical
wait_ms 250
type echo PANE_ACTIVE_RESIZE
enter
resize 900 540
wait_ms 60
resize 1180 720
wait_ms 60
resize 1080 660
wait_ms 150
exec_action select_tab_2
wait_ms 150
exec_action select_tab_1
wait_ms 150
exec_action close_tab
wait_ms 300
exec_action close_tab
"@ | Set-Content $script -Encoding UTF8

    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', 'cmd', '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    if (-not $proc.WaitForExit(25000)) {
        Stop-ProcessTree $proc.Id
        throw 'multi_work timed out'
    }
    if ($proc.ExitCode -ne 0) { throw "multi_work exited with code $($proc.ExitCode)" }
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $preps = @($j.frame_samples | ForEach-Object { [double]$_.prep_us }) | Sort-Object
    $presents = @($j.frame_samples | ForEach-Object { [double]$_.present_us }) | Sort-Object
    $resizes = @($j.resize_samples | ForEach-Object { [double]$_.total_us }) | Sort-Object
    return [ordered]@{
        exit_code = $proc.ExitCode
        frames_presented = $j.frames_presented
        prep_med_us = if ($preps.Count -gt 0) { [Math]::Round($preps[[int]($preps.Count / 2)], 2) } else { 0 }
        present_med_us = if ($presents.Count -gt 0) { [Math]::Round($presents[[int]($presents.Count / 2)], 2) } else { 0 }
        resize_4pane_med_us = if ($resizes.Count -gt 0) { [Math]::Round($resizes[[int]($resizes.Count / 2)], 2) } else { 0 }
        tab_switch_count = [int]$j.tab_switch_count
        tab_switch_avg_us = [Math]::Round([double]$j.tab_switch_avg_us, 2)
        tab_switch_max_us = [Math]::Round([double]$j.tab_switch_max_us, 2)
        raw_diag = 'raw/multi_work.diag.json'
    }
}

$tab1 = Measure-Arrangement 'tabs_1' 'tabs' 1
$tab2 = Measure-Arrangement 'tabs_2' 'tabs' 2
$tab4 = Measure-Arrangement 'tabs_4' 'tabs' 4
$tab8 = Measure-Arrangement 'tabs_8' 'tabs' 8
$pane2 = Measure-Arrangement 'panes_2' 'panes' 2
$pane4 = Measure-Arrangement 'panes_4' 'panes' 4
$pane8 = Measure-Arrangement 'panes_8' 'panes' 8
$tabSwitch = Measure-TabSwitchLatency
$reclaim = Measure-Reclamation
$work = Measure-MultiSessionWorkloads

$reclaim.after_tabs_closed.delta_vs_tabs_1_private_mib = [Math]::Round($reclaim.after_tabs_closed.app_private_mib - $tab1.app_private_mib, 3)
$reclaim.after_tabs_closed.delta_vs_tabs_1_ws_mib = [Math]::Round($reclaim.after_tabs_closed.app_ws_mib - $tab1.app_ws_mib, 3)
$reclaim.after_tabs_closed.delta_vs_tabs_1_handles = $reclaim.after_tabs_closed.app_handles - $tab1.app_handles
$reclaim.after_panes_closed.delta_vs_tabs_1_private_mib = [Math]::Round($reclaim.after_panes_closed.app_private_mib - $tab1.app_private_mib, 3)
$reclaim.after_panes_closed.delta_vs_tabs_1_ws_mib = [Math]::Round($reclaim.after_panes_closed.app_ws_mib - $tab1.app_ws_mib, 3)
$reclaim.after_panes_closed.delta_vs_tabs_1_handles = $reclaim.after_panes_closed.app_handles - $tab1.app_handles

$report = [ordered]@{
    timestamp_utc = (Get-Date).ToUniversalTime().ToString('o')
    exe_path = $Exe
    exe_bytes = (Get-Item $exePath).Length
    tabs = @($tab1, $tab2, $tab4, $tab8)
    panes = @($pane2, $pane4, $pane8)
    marginal_per_extra_tab_priv_mib = [Math]::Round(($tab8.app_private_mib - $tab1.app_private_mib) / 7.0, 3)
    marginal_per_extra_tab_ws_mib = [Math]::Round(($tab8.app_ws_mib - $tab1.app_ws_mib) / 7.0, 3)
    marginal_per_extra_pane_priv_mib = [Math]::Round(($pane8.app_private_mib - $tab1.app_private_mib) / 7.0, 3)
    marginal_per_extra_pane_ws_mib = [Math]::Round(($pane8.app_ws_mib - $tab1.app_ws_mib) / 7.0, 3)
    new_session_tabs_8_attach_avg_us = $tab8.new_session_attach_avg_us
    new_session_tabs_8_attach_max_us = $tab8.new_session_attach_max_us
    new_session_panes_8_attach_avg_us = $pane8.new_session_attach_avg_us
    new_session_panes_8_attach_max_us = $pane8.new_session_attach_max_us
    tab_switch = $tabSwitch
    reclamation = $reclaim
    workloads = $work
}

$json = $report | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText((Join-Path $outWork (Split-Path -Leaf $OutJson)), $json, [System.Text.Encoding]::UTF8)
Write-Output "Wrote multi-session benchmark to $OutJson"
foreach ($row in @($tab1, $tab2, $tab4, $tab8, $pane2, $pane4, $pane8)) {
    Write-Output ("[{0}] priv={1:N2}MiB ws={2:N2}MiB handles={3} threads={4} cpu={5}% gpu_ded={6:N2}MiB children={7}({8:N2}MiB priv) init={9}ms first_frame={10}ms new_sess_avg={11}us max={12}us" -f $row.label, $row.app_private_mib, $row.app_ws_mib, $row.app_handles, $row.app_threads, $row.app_cpu_pct, $row.gpu_dedicated_mib, $row.child_tree.descendant_count, $row.child_tree.descendant_private_mib, $row.startup_init_ms, $row.first_frame_ms, $row.new_session_attach_avg_us, $row.new_session_attach_max_us)
}
Write-Output ("Marginal per extra session: tabs priv={0:N2}MiB ws={1:N2}MiB | panes priv={2:N2}MiB ws={3:N2}MiB" -f $report.marginal_per_extra_tab_priv_mib, $report.marginal_per_extra_tab_ws_mib, $report.marginal_per_extra_pane_priv_mib, $report.marginal_per_extra_pane_ws_mib)
Write-Output ("Tab switch (20): avg={0}us max={1}us frames={2}" -f $tabSwitch.tab_switch_avg_us, $tabSwitch.tab_switch_max_us, $tabSwitch.frames_presented)
Write-Output ("Reclamation: tabs_closed priv={0:N2}MiB(delta={1:N2}) handles={2}(delta={3}) children={4}; panes_closed priv={5:N2}MiB(delta={6:N2}) handles={7}(delta={8}) children={9}" -f $reclaim.after_tabs_closed.app_private_mib, $reclaim.after_tabs_closed.delta_vs_tabs_1_private_mib, $reclaim.after_tabs_closed.app_handles, $reclaim.after_tabs_closed.delta_vs_tabs_1_handles, $reclaim.after_tabs_closed.child_tree.descendant_count, $reclaim.after_panes_closed.app_private_mib, $reclaim.after_panes_closed.delta_vs_tabs_1_private_mib, $reclaim.after_panes_closed.app_handles, $reclaim.after_panes_closed.delta_vs_tabs_1_handles, $reclaim.after_panes_closed.child_tree.descendant_count)
Write-Output ("Workloads: prep_med={0}us present_med={1}us resize_4pane_med={2}us frames={3}" -f $work.prep_med_us, $work.present_med_us, $work.resize_4pane_med_us, $work.frames_presented)
