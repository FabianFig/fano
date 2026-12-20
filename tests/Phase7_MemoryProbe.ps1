param([string]$OutDir='cache/phase7-memory/probe',[int]$Trials=3)
$ErrorActionPreference='Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$root=[IO.Path]::GetFullPath($OutDir);New-Item -ItemType Directory -Force $root|Out-Null
$d=(Get-Content deps/dependencies.json -Raw|ConvertFrom-Json).dependencies
$zig=(Resolve-Path $d.zig.exe_path).Path
if((Get-FileHash $zig).Hash -ne $d.zig.exe_sha256 -or (Get-FileHash $d.libghostty_vt.dll_path).Hash -ne $d.libghostty_vt.dll_sha256){throw 'Pin mismatch'}
# The ABI module is produced from the pinned vt.h by the root build. No engine
# source or system setting is changed; run the isolated matrix first.
$abi=rg --files --hidden cache/phase7-memory/build-cache -g ghostty_abi.zig|Select-Object -First 1
if(-not $abi){throw 'Run isolated Phase7 memory build first to translate the pinned ABI'}
$bundle=$d.libghostty_vt.bundle_dir
$exe=Join-Path $root 'probe.exe'
& $zig build-exe -O ReleaseFast "$bundle/lib/ghostty-vt.lib" -lc -lpsapi -lkernel32 --dep ghostty '-Mroot=tests/Phase7_MemoryProbe.zig' "-Mghostty=$abi" "-femit-bin=$exe" --cache-dir cache/phase7-memory/probe-cache *> (Join-Path $root 'build.log')
if($LASTEXITCODE -ne 0){throw 'Probe build failed'}
Copy-Item $d.libghostty_vt.dll_path (Join-Path $root 'ghostty-vt.dll')
for($i=0;$i -lt $Trials;$i++){& $exe *> (Join-Path $root "trial-$i.txt");if($LASTEXITCODE -ne 0){throw 'Probe failed'}}
[pscustomobject]@{BuildSha256=(Get-FileHash $exe).Hash;SourceSha256=(Get-FileHash tests/Phase7_MemoryProbe.zig).Hash;AbiSha256=(Get-FileHash $abi).Hash;CompilerSha256=$d.zig.exe_sha256;EngineSha256=$d.libghostty_vt.dll_sha256;Trials=$Trials;Endpoint='OS private charge / working set in isolated no-renderer no-PTY process';Units='bytes';Variables='Ghostty scrollback ceiling and output; standard stack commit versus native same-size stack reservation'}|ConvertTo-Json|Set-Content (Join-Path $root 'parameters.json')
Write-Output "PHASE7_MEMORY_PROBE PASS trials=$Trials"
