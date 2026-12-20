# Development

Build on Windows x64 with PowerShell 7.2+, Git for Windows (including its OpenSSL executable), an installed Windows SDK resource compiler `rc.exe`, and enough disk space for Zig caches. These are prerequisites, not installed by the build. Runtime use does not require Zig, SDK, Git or PowerShell 7; a configured shell must exist.

```powershell
pwsh -NoProfile -File .\tools\Acquire-BuildDependencies.ps1 -Download
pwsh -NoProfile -File .\Build.ps1 -Optimize All
pwsh -NoProfile -File .\Build.ps1 -Optimize All -Graphics
```

The new acquisition entry point deliberately runs the pinned signature-verification helpers under PowerShell 7, whose .NET APIs they require. It verifies the exact Zig/DLL/parser pins in `deps/dependencies.json`. An offline build can provision the same verified bundle layouts and use `-VerifyOnly`; there is no automatic compiler update. Network acquisition is explicit. Neither build variant requires preview ConPTY to compile.

Ordinary output: `build/{debug,release-safe,release-fast}/bin/fano.exe`; graphics: `build/candidate/<mode>/bin/fano-gfx.exe`. Keep `ghostty-vt.dll` beside the executable. Build.ps1 discovers rc.exe without modifying system settings. Tests and build helpers are not runtime distribution files.

For an exported snapshot, `SOURCE_MANIFEST.json` lists every payload file's byte length and SHA-256. Its `source_id` hashes UTF-8 lines `path<TAB>sha256<TAB>bytes<LF>` sorted ordinally by relative path; the manifest itself is excluded to avoid a self-reference. Supply that exact ID:

```powershell
$id = (Get-Content SOURCE_MANIFEST.json -Raw | ConvertFrom-Json).source_id
pwsh -NoProfile -File .\Build.ps1 -Optimize ReleaseFast -Release -SourceId $id
```

`-Release` labels a candidate `0.1.0-alpha+rc.1.source.<first16>`; it does not tag or publish. An ordinary development build says `+dev.source.unrecorded`. The identity describes exported content, not a clean tagged Git checkout. Verify all manifest hashes before using an ID; modifying any source requires a new identity. Binary/archive reproducibility has not been established; compiler/SDK, paths, debug data and ZIP timestamps may affect bytes.

## Qualification

Set process-local PATH to the installed SDK x64 rc.exe directory when invoking Zig directly (Build.ps1 does this automatically):

```powershell
$zig = (Get-Content deps/dependencies.json -Raw | ConvertFrom-Json).dependencies.zig.exe_path
foreach ($mode in 'Debug','ReleaseSafe','ReleaseFast') {
  & $zig build test -Dgraphics=false "-Doptimize=$mode" --summary all
  if ($LASTEXITCODE) { throw 'ordinary test failure' }
  & $zig build test-graphics -Dgraphics=true "-Doptimize=$mode" --summary all
  if ($LASTEXITCODE) { throw 'module test failure' }
}
```

The ordinary test root uses each requested mode; its imported terminal module retains ReleaseSafe. Actual application builds use the requested mode throughout. Hidden application harnesses accept `-Exe` and fresh `-OutDir` paths: `Phase6_Keyboard`, `Phase6_Workspaces`, `Phase6_AuditClosure`, `Phase7_Diagnostics`, `Phase7_Replay`, `Phase7_ReplayViewer`, `Phase7_MultiSession`, `Phase7_Paste` and `Phase7_NativePaste`. Desktop/GPU/installed-shell prerequisites differ. Some historical harnesses open windows unless explicitly given their documented hidden switch; do not run them unattended without checking.

`zig fmt --check src tests build.zig` and `git diff --check` check formatting. Defect reports should include actual commands and sanitized evidence. The GitHub workflow is a proposed CI configuration; local preparation does not establish that hosted CI passed.
