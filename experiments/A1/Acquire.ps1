param([switch]$Download,[string]$ArchiveName="zig.zip")
$ErrorActionPreference='Stop'
Set-Location $PSScriptRoot
$d=(New-Item -ItemType Directory -Force toolchain).FullName
$url='https://ziglang.org/download/0.17.1/zig-x86_64-windows-0.17.1.zip'
$expected='b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e'
if($Download){
 Invoke-WebRequest $url -OutFile "$d/zig.zip"
 Invoke-WebRequest "$url.minisig" -OutFile "$d/zig.zip.minisig"
}
$archive=Join-Path $d $ArchiveName
$hash=(Get-FileHash $archive).Hash
if($hash -ne $expected){throw 'Zig published checksum mismatch'}
$openssl=Join-Path (Split-Path (Split-Path (Get-Command git).Source)) 'usr/bin/openssl.exe'
$keyText='RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U'
$key=[Convert]::FromBase64String($keyText)
$lines=Get-Content "$d/zig.zip.minisig"
$sig=[Convert]::FromBase64String($lines[1])
if([Text.Encoding]::ASCII.GetString($sig,0,2) -cne 'ED' -or [Convert]::ToHexString($sig[2..9]) -cne [Convert]::ToHexString($key[2..9])){throw 'Wrong signature format or key'}
[IO.File]::WriteAllBytes("$d/key.der",([Convert]::FromHexString('302A300506032B6570032100')+$key[10..41]))
[IO.File]::WriteAllBytes("$d/signature", $sig[10..73])
& $openssl dgst -blake2b512 -binary -out "$d/digest" $archive
if($LASTEXITCODE){throw 'Hash failed'}
& $openssl pkeyutl -verify -pubin -keyform DER -inkey "$d/key.der" -rawin -in "$d/digest" -sigfile "$d/signature"
if($LASTEXITCODE){throw 'Invalid Zig publisher signature'}
[IO.File]::WriteAllBytes("$d/comment",($sig[10..73]+[Text.Encoding]::UTF8.GetBytes($lines[2].Substring(17))))
[IO.File]::WriteAllBytes("$d/global",[Convert]::FromBase64String($lines[3]))
& $openssl pkeyutl -verify -pubin -keyform DER -inkey "$d/key.der" -rawin -in "$d/comment" -sigfile "$d/global"
if($LASTEXITCODE){throw 'Invalid Zig publisher trusted comment'}
Expand-Archive $archive "$d/0.17.1" -Force
$exe="$d/0.17.1/zig-x86_64-windows-0.17.1/zig.exe"
$version=& $exe version
if($LASTEXITCODE -or $version -cne '0.17.1'){throw 'Unexpected compiler identity'}
@{url=$url;actualArchive=$ArchiveName;archiveSha256=$hash;exeSha256=(Get-FileHash $exe).Hash;version=$version;target='x86_64-windows-gnu';
 publicKey=$keyText;verified='Archive and trusted comment Ed25519 signatures, archive SHA-256';license='MIT (Expat) and bundled notices, archive LICENSE';
 ghosttyCommit='58deb5fb92503433c9da25047f9e7932b0ef1a2c';ghosttyCompilerRule='0.17.x, patch >= 0'}|ConvertTo-Json|Set-Content toolchain-manifest.json
