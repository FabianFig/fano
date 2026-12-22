#Requires -Version 7.2
param([string]$OutDir='build/staging/fano-v0.1.0-alpha-source-rc1')
$ErrorActionPreference='Stop'
$root=(Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$out=[IO.Path]::GetFullPath((Join-Path $root $OutDir))
$prefix=(Join-Path $root 'build/staging').TrimEnd('\')+'\'
if (-not $out.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $out)) { throw 'Choose a new directory inside build/staging; existing outputs are protected.' }
$paths=[Collections.Generic.List[string]]::new()
foreach($file in @('README.md','LICENSE','VERSION','THIRD_PARTY_NOTICES.md','CHANGELOG.md','CONTRIBUTING.md','SECURITY.md','.gitignore','Build.ps1','Run.ps1','build.zig','deps/Acquire.ps1','deps/dependencies.json','experiments/A0/Verify.ps1','experiments/A1/Acquire.ps1','docs/WORKSPACES.md','tools/compile_shaders.cpp','tools/Prepare-Icon.ps1','tools/Acquire-BuildDependencies.ps1','tools/Stage-ReleaseSource.ps1','tools/Package-ReleaseCandidate.ps1')) { $paths.Add($file) }
foreach($dir in @('src','shaders','config','shell-integration','examples','tests','licenses','docs/public','.github','assets')) {
 foreach($file in Get-ChildItem -LiteralPath (Join-Path $root $dir) -Recurse -File) {
  if($file.Extension -notin '.zig','.cpp','.h','.hlsl','.toml','.ps1','.sh','.bash','.fish','.conf','.md','.txt','.json','.yml','.yaml','.ico','.png') { continue }
  $paths.Add([IO.Path]::GetRelativePath($root,$file.FullName).Replace('\','/'))
 }
}
foreach($file in @('vendor/tomlc17/LICENSE','vendor/tomlc17/tomlc17.c','vendor/tomlc17/tomlc17.h','tests/fixtures/fonts/NotoSansArabic.ttf')) { $paths.Add($file) }
$inventory=@($paths | Select-Object -Unique)
[array]::Sort($inventory,[StringComparer]::Ordinal)
New-Item -ItemType Directory -Path $out | Out-Null
foreach($relative in $inventory) {
 if($relative -match '(^|/)(AGENTS|PROJECT|PROGRESS|PHASE\d[^/]*)\.md$|(^|/)(cache|research|measured|\.git)/|\.local\.') { throw "Forbidden source path: $relative" }
 $target=Join-Path $out $relative
 New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
 Copy-Item -LiteralPath (Join-Path $root $relative) -Destination $target
}
# Public metadata omits the owner-local backend record. Compile-time public
# runtime hashes remain in conpty.zig for fail-closed optional verification.
$pinPath=Join-Path $out 'deps/dependencies.json'
$pins=Get-Content $pinPath -Raw | ConvertFrom-Json
$pins.dependencies.PSObject.Properties.Remove('conpty_preview_optional')
$pins | ConvertTo-Json -Depth 10 | Set-Content $pinPath
$files=@(foreach($relative in $inventory){$f=Get-Item -LiteralPath (Join-Path $out $relative);[ordered]@{path=$relative;sha256=(Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash;bytes=$f.Length}})
$canonical=($files | ForEach-Object { "$($_.path)`t$($_.sha256)`t$($_.bytes)`n" }) -join ''
$id=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canonical)))
[ordered]@{schema=1;version=(Get-Content (Join-Path $out 'VERSION') -Raw).Trim();candidate='rc.1';source_id=$id;origin='Uncommitted development-tree export; no public history or clean tag claimed';identity_algorithm='SHA256 of ordinally sorted UTF8 path<TAB>uppercase sha256<TAB>decimal bytes<LF> lines; excludes this manifest';derived='deps/dependencies.json omits private optional-backend record';file_count=$files.Count;files=$files} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $out 'SOURCE_MANIFEST.json')
Write-Output "Source snapshot: $out ($($files.Count) payload files), source_id=$id"
