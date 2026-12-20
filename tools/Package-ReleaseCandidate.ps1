#Requires -Version 7.2
param(
 [Parameter(Mandatory)][string]$SourceDir,
 [Parameter(Mandatory)][string]$OrdinaryBin,
 [Parameter(Mandatory)][string]$GraphicsBin,
 [string]$OutDir='build/staging/fano-v0.1.0-alpha-rc1'
)
$ErrorActionPreference='Stop'
$root=(Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$source=(Resolve-Path -LiteralPath $SourceDir).Path
$manifest=Get-Content (Join-Path $source 'SOURCE_MANIFEST.json') -Raw | ConvertFrom-Json
$out=[IO.Path]::GetFullPath((Join-Path $root $OutDir))
$prefix=(Join-Path $root 'build/staging').TrimEnd('\')+'\'
if(-not $out.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $out)) { throw 'Choose a new output inside build/staging.' }
foreach($row in $manifest.files){$file=Get-Item -LiteralPath (Join-Path $source $row.path);if($file.Length -ne $row.bytes -or (Get-FileHash $file.FullName).Hash -ne $row.sha256){throw "Source differs: $($row.path)"}}
New-Item -ItemType Directory -Path $out | Out-Null
$packages=@()
foreach($kind in @('ordinary','graphics')) {
 $name=if($kind -eq 'ordinary'){'fano.exe'}else{'fano-gfx.exe'}
 $bin=(Resolve-Path -LiteralPath $(if($kind -eq 'ordinary'){$OrdinaryBin}else{$GraphicsBin})).Path
 $exe=Join-Path $bin $name
 $identity=[Diagnostics.FileVersionInfo]::GetVersionInfo($exe).ProductVersion
 $expected="$($manifest.version)+rc.1.source.$($manifest.source_id.Substring(0,16))"
 if($identity -ne $expected){throw "Executable provenance mismatch: $identity expected $expected"}
 $dir=Join-Path $out $kind
 New-Item -ItemType Directory -Path $dir | Out-Null
 Copy-Item -LiteralPath $exe,(Join-Path $bin 'ghostty-vt.dll') -Destination $dir
 foreach($file in @('README.md','LICENSE','VERSION','THIRD_PARTY_NOTICES.md','CHANGELOG.md','SECURITY.md','CONTRIBUTING.md','SOURCE_MANIFEST.json')){Copy-Item -LiteralPath (Join-Path $source $file) -Destination $dir}
 foreach($sub in @('config','shell-integration','examples','docs','licenses')){
  if($sub -eq 'docs'){
   New-Item -ItemType Directory -Path (Join-Path $dir 'docs') | Out-Null
   Copy-Item -LiteralPath (Join-Path $source 'docs/public') -Destination (Join-Path $dir 'docs/public') -Recurse
   Copy-Item -LiteralPath (Join-Path $source 'docs/WORKSPACES.md') -Destination (Join-Path $dir 'docs')
  }else{Copy-Item -LiteralPath (Join-Path $source $sub) -Destination (Join-Path $dir $sub) -Recurse}
 }
 Copy-Item -LiteralPath (Join-Path $source 'config/default.toml') -Destination (Join-Path $dir 'default.toml')
 $items=@(Get-ChildItem -LiteralPath $dir -Recurse -File | Sort-Object FullName | ForEach-Object {[ordered]@{path=[IO.Path]::GetRelativePath($dir,$_.FullName).Replace('\','/');bytes=$_.Length;sha256=(Get-FileHash $_.FullName).Hash}})
 $zipName=if($kind -eq 'ordinary'){"fano-v$($manifest.version)-windows-x64.zip"}else{"fano-v$($manifest.version)-windows-x64-graphics-experimental.zip"}
 $zip=Join-Path $out $zipName
 Compress-Archive -Path (Join-Path $dir '*') -DestinationPath $zip -CompressionLevel Optimal
 $packages += [ordered]@{kind=$kind;archive=$zipName;sha256=(Get-FileHash $zip).Hash;compressed_bytes=(Get-Item $zip).Length;extracted_bytes=($items.bytes | Measure-Object -Sum).Sum;file_count=$items.Count;executable_version=$identity;source_id=$manifest.source_id;preview_included=$false;files=$items}
}
# Source archive has no Git history, toolchains, build caches or private logs.
$sourceZip=Join-Path $out "fano-v$($manifest.version)-source.zip"
[IO.Compression.ZipFile]::CreateFromDirectory($source,$sourceZip,[IO.Compression.CompressionLevel]::Optimal,$false)
$packages | ConvertTo-Json -Depth 7 | Set-Content (Join-Path $out 'PACKAGES.json')
Get-ChildItem $out -Filter '*.zip' -File | ForEach-Object { '{0}  {1}' -f (Get-FileHash $_.FullName).Hash,$_.Name } | Set-Content (Join-Path $out 'SHA256SUMS.txt')
Get-ChildItem $out -Filter '*.zip' -File | Select-Object Name,Length
