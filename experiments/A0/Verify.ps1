param([switch]$Download)
$ErrorActionPreference='Stop'
Set-Location $PSScriptRoot
$vendor=(New-Item -ItemType Directory -Force vendor).FullName
$version='1.1.0'
$name="ghostty-vt-$version-x86_64-windows-gnu"
$url="https://release.files.ghostty.org/libghostty-vt/$version"
$commit='58deb5fb92503433c9da25047f9e7932b0ef1a2c'
if($Download){
 foreach($file in "$name.zip","$name.zip.minisig",'SHA256SUMS','SHA256SUMS.minisig'){
  Invoke-WebRequest "$url/$file" -OutFile "$vendor/$file"
 }
}
$openssl=Join-Path (Split-Path (Split-Path (Get-Command git).Source)) 'usr/bin/openssl.exe'
$key=[Convert]::FromBase64String('RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV')
[IO.File]::WriteAllBytes("$vendor/ed25519.der",([Convert]::FromHexString('302A300506032B6570032100')+$key[10..41]))
foreach($file in "$name.zip",'SHA256SUMS'){
 $lines=Get-Content "$vendor/$file.minisig"
 $sig=[Convert]::FromBase64String($lines[1])
 if([Text.Encoding]::ASCII.GetString($sig,0,2) -cne 'ED' -or [Convert]::ToHexString($sig[2..9]) -cne [Convert]::ToHexString($key[2..9])){throw 'Unexpected signature header'}
 [IO.File]::WriteAllBytes("$vendor/signature.bin",$sig[10..73])
 & $openssl dgst -blake2b512 -binary -out "$vendor/digest.bin" "$vendor/$file"
 if($LASTEXITCODE){throw 'Blake2b failed'}
 & $openssl pkeyutl -verify -pubin -keyform DER -inkey "$vendor/ed25519.der" -rawin -in "$vendor/digest.bin" -sigfile "$vendor/signature.bin"
 if($LASTEXITCODE){throw "Publisher signature failed for $file"}
 $comment=$lines[2].Substring('trusted comment: '.Length)
 [IO.File]::WriteAllBytes("$vendor/comment.bin",($sig[10..73]+[Text.Encoding]::UTF8.GetBytes($comment)))
 [IO.File]::WriteAllBytes("$vendor/global.bin",[Convert]::FromBase64String($lines[3]))
 & $openssl pkeyutl -verify -pubin -keyform DER -inkey "$vendor/ed25519.der" -rawin -in "$vendor/comment.bin" -sigfile "$vendor/global.bin"
 if($LASTEXITCODE){throw "Publisher trusted comment signature failed for $file"}
}
$zipHash=(Get-FileHash "$vendor/$name.zip").Hash
$line=Get-Content "$vendor/SHA256SUMS"|Where-Object {$_ -match "  $([regex]::Escape($name)).zip$"}
if($zipHash -ne ($line -split ' ')[0]){throw 'Signed checksum mismatch'}
Expand-Archive "$vendor/$name.zip" "$vendor/$version" -Force
$root="$vendor/$version/$name"
$headers=@(Get-ChildItem "$root/include" -Recurse -File|ForEach-Object{
 $rel=[IO.Path]::GetRelativePath($root,$_.FullName).Replace('\','/')
 $hash=(Get-FileHash $_).Hash
 if($Download){
  $ref="$vendor/reference.h"
  Invoke-WebRequest "https://raw.githubusercontent.com/ghostty-org/ghostty/$commit/$rel" -OutFile $ref
  if((Get-FileHash $ref).Hash -ne $hash){throw "Header mismatch $rel"}
 }
 @{path=$rel;sha256=$hash}
})
$dll="$root/bin/ghostty-vt.dll"
$b=[IO.File]::ReadAllBytes($dll)
$stream=[IO.MemoryStream]::new($b)
$pe=[Reflection.PortableExecutable.PEReader]::new($stream)
function Offset([uint32]$rva){
 foreach($section in $pe.PEHeaders.SectionHeaders){
  if($rva -ge $section.VirtualAddress -and $rva -lt ($section.VirtualAddress+$section.SizeOfRawData)){
   return [int]($section.PointerToRawData+$rva-$section.VirtualAddress)
  }
 }
 throw "RVA outside file: $rva"
}
function Z([int]$p){
 [Text.Encoding]::ASCII.GetString($b,$p,[Array]::IndexOf($b,[byte]0,$p)-$p)
}
if($pe.PEHeaders.CoffHeader.Machine -ne 'Amd64' -or $pe.PEHeaders.PEHeader.Magic -ne 'PE32Plus'){throw 'Unexpected PE'}
$p=Offset $pe.PEHeaders.PEHeader.ExportTableDirectory.RelativeVirtualAddress
$n=[BitConverter]::ToUInt32($b,$p+24)
$names=Offset ([BitConverter]::ToUInt32($b,$p+32))
$exports=@(for($i=0;$i -lt $n;$i++){Z (Offset ([BitConverter]::ToUInt32($b,$names+4*$i)))})
$p=Offset $pe.PEHeaders.PEHeader.ImportTableDirectory.RelativeVirtualAddress
$imports=@(while(($rva=[BitConverter]::ToUInt32($b,$p+12)) -ne 0){Z (Offset $rva);$p+=20})
$pe.Dispose()
@{url="$url/$name.zip";commit=$commit;tag='vt-1.1.0';zipSha256=$zipHash;dllSha256=(Get-FileHash $dll).Hash;
  signature='Both Minisign hashed Ed25519 signatures and trusted comments verified with Git for Windows OpenSSL';
  publicKey=[Convert]::ToBase64String($key);headerSourceChecked=[bool]$Download;headers=$headers;
  authenticode=(Get-AuthenticodeSignature $dll).Status.ToString(); architecture='AMD64 PE32+';imports=$imports;exports=$exports;
  license='MIT library and bundled third-party notices in the release LICENSE'}|ConvertTo-Json -Depth 5|Set-Content acquisition.json

