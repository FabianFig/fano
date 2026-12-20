param(
    [string]$Exe = 'build/release-fast/bin/fano.exe',
    [string]$OutJson = 'cache/phase3a-baseline/baseline.json',
    [string]$Tag = 'pre-change'
)

$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$exePath = (Resolve-Path $Exe).Path
$binDir = Split-Path -Parent $exePath
$outDir = Split-Path -Parent $OutJson
New-Item -ItemType Directory -Force $outDir | Out-Null
$outWork = (Resolve-Path $outDir).Path

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class VmQueryHelper {
    [StructLayout(LayoutKind.Sequential)]
    public struct MEMORY_BASIC_INFORMATION {
        public IntPtr BaseAddress;
        public IntPtr AllocationBase;
        public uint AllocationProtect;
        public ushort PartitionId;
        public IntPtr RegionSize;
        public uint State;
        public uint Protect;
        public uint Type;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll")]
    public static extern UIntPtr VirtualQueryEx(IntPtr hProcess, IntPtr lpAddress, out MEMORY_BASIC_INFORMATION lpBuffer, UIntPtr dwLength);

    public static void SummarizeCommit(uint pid, out ulong privCommit, out ulong mappedCommit, out ulong imageCommit, out ulong largestPrivRegion, out ulong countOver1MiB) {
        privCommit = 0; mappedCommit = 0; imageCommit = 0; largestPrivRegion = 0; countOver1MiB = 0;
        IntPtr h = OpenProcess(0x0410 /* QUERY_INFORMATION | VM_READ */, false, pid);
        if (h == IntPtr.Zero) return;
        try {
            ulong addr = 0;
            ulong maxAddr = 0x7FFFFFFEFFFFUL;
            MEMORY_BASIC_INFORMATION mbi;
            UIntPtr sz = (UIntPtr)Marshal.SizeOf(typeof(MEMORY_BASIC_INFORMATION));
            while (addr < maxAddr && VirtualQueryEx(h, (IntPtr)(long)addr, out mbi, sz) != UIntPtr.Zero) {
                ulong rsize = (ulong)mbi.RegionSize.ToInt64();
                if (mbi.State == 0x1000 /* MEM_COMMIT */) {
                    if (mbi.Type == 0x20000 /* MEM_PRIVATE */) {
                        privCommit += rsize;
                        if (rsize > largestPrivRegion) largestPrivRegion = rsize;
                        if (rsize >= 1048576) countOver1MiB++;
                    } else if (mbi.Type == 0x40000 /* MEM_MAPPED */) {
                        mappedCommit += rsize;
                    } else if (mbi.Type == 0x1000000 /* MEM_IMAGE */) {
                        imageCommit += rsize;
                    }
                }
                ulong next = addr + rsize;
                if (next <= addr) break;
                addr = next;
            }
        } finally {
            CloseHandle(h);
        }
    }
}
"@

function Format-WinArgs([string[]]$ArgList) {
    return ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_.Replace('"', '\"')) + '"' }
        elseif ($_ -eq '') { '""' }
        else { $_ }
    }) -join ' '
}

function Get-Stats([double[]]$Values) {
    if (-not $Values -or $Values.Count -eq 0) {
        return [ordered]@{ n = 0; min = 0; median = 0; p95 = 0; max = 0 }
    }
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    $mid = if ($n % 2 -eq 1) { $sorted[[int]($n / 2)] } else { 0.5 * ($sorted[$n / 2 - 1] + $sorted[$n / 2]) }
    $p95Idx = [Math]::Min($n - 1, [int][Math]::Ceiling(0.95 * $n) - 1)
    return [ordered]@{
        n = $n
        min = [Math]::Round($sorted[0], 3)
        median = [Math]::Round($mid, 3)
        p95 = [Math]::Round($sorted[$p95Idx], 3)
        max = [Math]::Round($sorted[$n - 1], 3)
    }
}

function Invoke-OneTrial([string[]]$ArgList, [int]$TimeoutMs = 20000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs $ArgList) -WorkingDirectory $binDir -PassThru
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "Benchmark run timed out after ${TimeoutMs}ms"
    }
    $sw.Stop()
    return [ordered]@{
        exit_code = $p.ExitCode
        wall_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 3)
    }
}

function Measure-Startup([string]$Label, [string]$Prof, [string]$ShellArgs, [int]$Count = 8) {
    $wall = @()
    $initMs = @()
    $firstFrameMs = @()
    $childSpawnMs = @()
    $childFirstByteMs = @()

    for ($i = 1; $i -le $Count; $i++) {
        $diag = Join-Path $outWork "${Label}_s_${i}.diag.json"
        if (Test-Path $diag) { Remove-Item $diag -Force }
        $r = Invoke-OneTrial @('--no-config', '--profile', $Prof, '--shell-args', $ShellArgs, '--diag-out', $diag) 20000
        if ($r.exit_code -ne 0) { throw "$Label startup trial $i exited $($r.exit_code)" }
        $j = Get-Content $diag -Raw | ConvertFrom-Json
        $wall += $r.wall_ms
        $initMs += ([double]$j.init_us / 1000.0)
        $firstFrameMs += ([double]$j.first_frame_from_entry_us / 1000.0)
        $childSpawnMs += [double]$j.child_spawn_ms
        $childFirstByteMs += [double]$j.child_first_byte_ms
        Remove-Item $diag -Force -ErrorAction SilentlyContinue
    }

    return [ordered]@{
        trials = $Count
        parent_wall_ms = Get-Stats $wall
        init_hwnd_ms = Get-Stats $initMs
        first_frame_ms = Get-Stats $firstFrameMs
        child_spawn_ms = Get-Stats $childSpawnMs
        child_first_byte_ms = Get-Stats $childFirstByteMs
    }
}

function Measure-Idle([string]$Label, [string]$Prof, [int]$WarmMs = 1500, [int]$WindowMs = 5000) {
    $diag = Join-Path $outWork "${Label}_idle.diag.json"
    $script = Join-Path $outWork "${Label}_idle.script"
@"
wait_ms $($WarmMs + $WindowMs + 2800)
quit
"@ | Set-Content $script -Encoding UTF8

    $logicalCpus = [Environment]::ProcessorCount
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgs @('--no-config', '--profile', $Prof, '--test-script', $script, '--diag-out', $diag)) -WorkingDirectory $binDir -PassThru
    Start-Sleep -Milliseconds $WarmMs
    $proc.Refresh()
    $cpu0 = $proc.TotalProcessorTime.TotalMilliseconds
    $t0 = Get-Date
    Start-Sleep -Milliseconds $WindowMs
    $proc.Refresh()
    $cpu1 = $proc.TotalProcessorTime.TotalMilliseconds
    $elapsedMs = ((Get-Date) - $t0).TotalMilliseconds

    $sample = [ordered]@{
        cpu_pct = [Math]::Round((($cpu1 - $cpu0) / ($elapsedMs * $logicalCpus)) * 100.0, 4)
        private_bytes = $proc.PrivateMemorySize64
        working_set_bytes = $proc.WorkingSet64
        peak_working_set_bytes = $proc.PeakWorkingSet64
        threads = $proc.Threads.Count
        handles = $proc.HandleCount
        vm_private_commit_bytes = 0
        vm_mapped_commit_bytes = 0
        vm_image_commit_bytes = 0
        vm_largest_private_region_bytes = 0
        vm_private_regions_ge_1mib = 0
        gpu_dedicated_bytes = 0
        gpu_shared_bytes = 0
    }

    [uint64]$privVm = 0; [uint64]$mappedVm = 0; [uint64]$imageVm = 0; [uint64]$maxReg = 0; [uint64]$bigRegs = 0
    [VmQueryHelper]::SummarizeCommit([uint32]$proc.Id, [ref]$privVm, [ref]$mappedVm, [ref]$imageVm, [ref]$maxReg, [ref]$bigRegs)
    $sample.vm_private_commit_bytes = $privVm
    $sample.vm_mapped_commit_bytes = $mappedVm
    $sample.vm_image_commit_bytes = $imageVm
    $sample.vm_largest_private_region_bytes = $maxReg
    $sample.vm_private_regions_ge_1mib = $bigRegs

    $gpuInfo = Get-CimInstance Win32_PerfRawData_GPUPerformanceCounters_GPUProcessMemory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "pid_$($proc.Id)_*" } | Select-Object -First 1
    if ($gpuInfo) {
        $sample.gpu_dedicated_bytes = [uint64]$gpuInfo.DedicatedUsage
        $sample.gpu_shared_bytes = [uint64]$gpuInfo.SharedUsage
    }

    if (-not $proc.WaitForExit(10000)) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "$Label idle quit timed out"
    }
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $sample.frames_presented = $j.frames_presented
    $sample.first_frame_ms = [Math]::Round([double]$j.first_frame_from_entry_us / 1000.0, 3)
    $sample.init_hwnd_ms = [Math]::Round([double]$j.init_us / 1000.0, 3)
    Remove-Item $diag, $script -Force -ErrorAction SilentlyContinue
    return $sample
}

function Measure-ThroughputFlood {
    $diag = Join-Path $outWork 'flood.diag.json'
    $script = Join-Path $outWork 'flood.script'
@"
wait_ms 600
type set "FM=FLOOD_"
enter
type cmd /c "for /l %i in (1,1,20000) do @echo FLOOD_ROW_%i_ABCDEFGHIJKLMNO" & echo %FM%END
enter
wait_text_strict FLOOD_END 25000
wait_ms 100
quit
"@ | Set-Content $script -Encoding UTF8

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-OneTrial @('--no-config', '--profile', 'cmd', '--test-script', $script, '--diag-out', $diag) 30000
    $sw.Stop()
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $preps = @($j.frame_samples | ForEach-Object { [double]$_.prep_us })
    $presents = @($j.frame_samples | ForEach-Object { [double]$_.present_us })
    Remove-Item $diag, $script -Force -ErrorAction SilentlyContinue
    return [ordered]@{
        exit_code = $r.exit_code
        wall_ms = $r.wall_ms
        pty_out_bytes = $j.pty_out_bytes
        pty_out_high_water = $j.pty_out_high_water
        pty_out_backpressure_waits = $j.pty_out_backpressure_waits
        frames_presented = $j.frames_presented
        prep_us = Get-Stats $preps
        present_us = Get-Stats $presents
    }
}

function Measure-ResizeStorm {
    $diag = Join-Path $outWork 'resize.diag.json'
    $script = Join-Path $outWork 'resize.script'
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('wait_ms 500')
    for ($i = 0; $i -lt 20; $i++) {
        $w = 880 + (($i % 5) * 90)
        $h = 540 + (($i % 4) * 65)
        [void]$sb.AppendLine("resize $w $h")
        [void]$sb.AppendLine('wait_ms 30')
    }
    [void]$sb.AppendLine('wait_ms 200')
    [void]$sb.AppendLine('quit')
    $sb.ToString() | Set-Content $script -Encoding UTF8

    $r = Invoke-OneTrial @('--no-config', '--profile', 'cmd', '--test-script', $script, '--diag-out', $diag) 20000
    $j = Get-Content $diag -Raw | ConvertFrom-Json
    $resUs = @($j.resize_samples | ForEach-Object { [double]$_.total_us })
    Remove-Item $diag, $script -Force -ErrorAction SilentlyContinue
    return [ordered]@{
        resize_ops_executed = $j.resize_ops_executed
        resize_coalesced_skips = $j.resize_coalesced_skips
        resize_us = Get-Stats $resUs
        frames_presented = $j.frames_presented
    }
}

function Measure-CycleGrowth([int]$Cycles = 30) {
    $handles = @()
    $privs = @()
    $walls = @()
    for ($c = 1; $c -le $Cycles; $c++) {
        $diag = Join-Path $outWork 'cycle_bench.diag.json'
        $r = Invoke-OneTrial @('--no-config', '--profile', 'cmd', '--shell-args', '/d /c exit 0', '--diag-out', $diag) 15000
        $j = Get-Content $diag -Raw | ConvertFrom-Json
        $handles += [double]$j.handle_count
        $privs += ([double]$j.private_bytes / 1048576.0)
        $walls += $r.wall_ms
    }
    Remove-Item (Join-Path $outWork 'cycle_bench.diag.json') -Force -ErrorAction SilentlyContinue
    return [ordered]@{
        cycles = $Cycles
        wall_ms = Get-Stats $walls
        handle_count = Get-Stats $handles
        private_mib = Get-Stats $privs
    }
}

Write-Output "Running benchmark [$Tag] against $exePath ..."
$report = [ordered]@{
    tag = $Tag
    timestamp_utc = (Get-Date).ToUniversalTime().ToString('o')
    exe_path = $Exe
    exe_bytes = (Get-Item $exePath).Length
    os_build = [System.Environment]::OSVersion.Version.ToString()
    logical_cpus = [Environment]::ProcessorCount
    startup_cmd_exit = Measure-Startup 'cmd_exit' 'cmd' '/d /c exit 0' 8
    startup_pwsh_exit = Measure-Startup 'pwsh_exit' 'pwsh' '-NoProfile -NoLogo -Command exit 0' 8
    idle_cmd_5s = Measure-Idle 'cmd' 'cmd' 1200 5000
    idle_pwsh_5s = Measure-Idle 'pwsh' 'pwsh' 1500 5000
    throughput_flood = Measure-ThroughputFlood
    resize_storm = Measure-ResizeStorm
    cycle_30 = Measure-CycleGrowth 30
}

$json = $report | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText((Join-Path $outWork (Split-Path -Leaf $OutJson)), $json, [System.Text.Encoding]::UTF8)
Write-Output "Wrote benchmark report to $OutJson"
Write-Output ("Startup cmd_exit wall_med={0}ms init_med={1}ms first_frame_med={2}ms" -f $report.startup_cmd_exit.parent_wall_ms.median, $report.startup_cmd_exit.init_hwnd_ms.median, $report.startup_cmd_exit.first_frame_ms.median)
Write-Output ("Startup pwsh_exit wall_med={0}ms child_spawn_med={1}ms" -f $report.startup_pwsh_exit.parent_wall_ms.median, $report.startup_pwsh_exit.child_spawn_ms.median)
Write-Output ("Idle cmd: priv={0:N2} MiB ws={1:N2} MiB gpu_ded={2:N2} MiB gpu_shared={3:N2} MiB cpu={4}% handles={5} threads={6}" -f ($report.idle_cmd_5s.private_bytes/1MB), ($report.idle_cmd_5s.working_set_bytes/1MB), ($report.idle_cmd_5s.gpu_dedicated_bytes/1MB), ($report.idle_cmd_5s.gpu_shared_bytes/1MB), $report.idle_cmd_5s.cpu_pct, $report.idle_cmd_5s.handles, $report.idle_cmd_5s.threads)
Write-Output ("Idle pwsh: priv={0:N2} MiB ws={1:N2} MiB gpu_ded={2:N2} MiB gpu_shared={3:N2} MiB cpu={4}% handles={5} threads={6}" -f ($report.idle_pwsh_5s.private_bytes/1MB), ($report.idle_pwsh_5s.working_set_bytes/1MB), ($report.idle_pwsh_5s.gpu_dedicated_bytes/1MB), ($report.idle_pwsh_5s.gpu_shared_bytes/1MB), $report.idle_pwsh_5s.cpu_pct, $report.idle_pwsh_5s.handles, $report.idle_pwsh_5s.threads)
Write-Output ("Flood: bytes={0} hw={1} bp={2} prep_med={3}us present_med={4}us wall={5}ms" -f $report.throughput_flood.pty_out_bytes, $report.throughput_flood.pty_out_high_water, $report.throughput_flood.pty_out_backpressure_waits, $report.throughput_flood.prep_us.median, $report.throughput_flood.present_us.median, $report.throughput_flood.wall_ms)
Write-Output ("Resize: ops={0} skips={1} resize_med={2}us" -f $report.resize_storm.resize_ops_executed, $report.resize_storm.resize_coalesced_skips, $report.resize_storm.resize_us.median)
Write-Output ("Cycles(30): handles={0}..{1} priv_mib={2:N2}..{3:N2}" -f $report.cycle_30.handle_count.min, $report.cycle_30.handle_count.max, $report.cycle_30.private_mib.min, $report.cycle_30.private_mib.max)
