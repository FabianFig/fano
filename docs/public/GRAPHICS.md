# Experimental graphics

Use the separate `fano-gfx.exe` archive. Its distributed default leaves graphics off. To opt in deliberately:

```powershell
.\fano-gfx.exe --config .\config\graphics-experimental.toml --conpty inbox
```

This enables the tested iTerm2 PNG path over inbox ConPTY. Ordinary `fano.exe` cannot enable graphics with this configuration. Kitty APC is disabled on inbox; it requires the exact digest-verified preview pair below. Application transport depends on the producer's console API as well as backend. No arbitrary compatible-version claim is made.

## Optional preview backend

Fano does not bundle preview ConPTY. The official [Microsoft.Windows.Console.ConPTY 1.26.261109003-preview NuGet page](https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY/1.26.261109003-preview) declares MIT licensing. The cached package's nuspec agrees; this does not replace review of the actual downloaded archive and any additional notices. Preview servicing and redistribution are not part of this Fano distribution.

Download that exact package using NuGet's **Download package** link (or the official `https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/1.26.261109003-preview/microsoft.windows.console.conpty.1.26.261109003-preview.nupkg` endpoint). Treat the nupkg as a ZIP. Read its license metadata, then extract **x64** `runtimes/win-x64/native/conpty.dll` and `build/native/runtimes/x64/OpenConsole.exe` into `backend/1.26.261109003-preview/` beside `fano-gfx.exe`. These are different directories in the package. Do not replace Windows system files. The required files and SHA-256 are:

| File | SHA-256 |
| --- | --- |
| conpty.dll | 82AED4CFB0BED1152FA144EBE8E71AD47B49B6C61586F2DAE8F0EA58947BADFD |
| OpenConsole.exe | 7E04EC7E4691ABF5308831D531CC2B7B8AC61E2B2F3EA52B51BDA810DDF7FF6A |

Use `Get-FileHash -Algorithm SHA256` to check both files. Fano verifies both again before loading and refuses a mismatch. Launch with the experimental config and `--conpty preview`. Acquisition is optional and performed by the user, never automatically by Fano.

## Scope and safety

Application-owned admission precedes decode and GPU creation; Ghostty's own graphics remain disabled in both executables. Direct RGB/RGBA, zlib and supported PNG, bounded placements/deletion/replacement and renderer recreation are implemented. PNG accepts non-interlaced 8-bit truecolor RGB/RGBA only. Kitty file/temp/shared memory, remote fetch, animations, placeholders, Sixel, JPEG and GIF are unsupported. iTerm2 filenames never authorize local path access.

Caps include 4096 pixels/dimension, 64 MiB decoded/image, 24 MiB encoded/transfer and 16 MiB compressed input. Default application accounting is 96 MiB CPU/GPU per session and 128 MiB CPU/96 MiB GPU per process. At most 96 logical placements plus 32 temporary rollback anchors are retained per session. Logical GPU accounting excludes driver overhead/residency. The process can reject new work under pressure. Runtime disable releases retained graphics; enabling or changing memory ceilings requires a restart. No font or external image decoder runtime is bundled.

Native Fastfetch 2.72.0 has earlier tested Kitty and iTerm2 routes using synthetic PNG logos. Use in-band `kitty`, not `kitty-direct` (file medium). Do not infer identical results from WSL or another client. Physical device removal, mixed-DPI presentation and final packaged-workstation acceptance remain manual checks; deterministic renderer recreation is a narrower automated endpoint.
