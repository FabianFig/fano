# Fano

Fano is a native Windows terminal emulator written in Zig, with `libghostty-vt` for terminal state and a small C++ bridge to Direct3D 11, DirectWrite and DirectComposition. Shell processes run through Windows ConPTY.

The first release candidate is **v0.1.0-alpha**. It is experimental; final owner acceptance and publication are separate steps.

## Features

- Native Windows rendering with Direct3D 11 and DirectWrite
- Tabs, split panes and multiple windows
- PowerShell, Command Prompt, WSL and Git Bash profiles
- Configurable keyboard shortcuts, fonts, colours and window appearance
- Acrylic transparency and minimal window decorations
- Scrollback search with regular expression support
- Optional command-scoped search, volatile command history and tracked output bookmarks
- Explicit plain-text export and bounded comparison of retained command output
- Declarative workspace save and explicit restoration from TOML
- Shell-aware path handling and drag-and-drop
- Kitty configuration import
- Action palette, protocol inspector, optional metrics, bounded capture and isolated replay
- Experimental Kitty and iTerm2 inline graphics

## Installation

When published, use the repository's Releases page. Choose `fano-v0.1.0-alpha-windows-x64.zip`, verify its published SHA-256 and extract it. Keep the files together; run `fano.exe --version`, then `fano.exe --profile pwsh` (or `--profile cmd`).

Two builds are available:

| Executable | Description |
| --- | --- |
| `fano.exe` | Standard terminal with inline graphics disabled |
| `fano-gfx.exe` | Experimental build with optional inline graphics |

Kitty graphics require a compatible preview ConPTY backend, which is not bundled with Fano. See the [compatibility documentation](docs/public/COMPATIBILITY.md) for current graphics support and limitations.

## Configuration

Fano uses TOML configuration files. The default user configuration location is:

```text
%APPDATA%\fano\config.toml
```

A default configuration is included with each release.

The archive includes `default.toml`. Use `config.toml` beside the executable for portable overrides or pass `--config <path>`. Fano never edits shell profiles. Press **Ctrl+Alt+Shift+F** for the action palette; `--list-keybindings` prints effective shortcuts. See [installation and shell integration](docs/public/INSTALLATION.md) for precedence, separate privacy opt-ins and Kitty migration.

## Building from source

Windows x64, PowerShell 7.2+, Git for Windows/OpenSSL and the Windows SDK resource compiler are build prerequisites. With those already installed:

```powershell
pwsh -NoProfile -File .\tools\Acquire-BuildDependencies.ps1 -Download
pwsh -NoProfile -File .\Build.ps1 -Optimize ReleaseFast
```

For dependency requirements, experimental graphics builds and tests, see [Development](docs/public/DEVELOPMENT.md).

## Documentation

- [Installation and configuration](docs/public/INSTALLATION.md)
- [Compatibility](docs/public/COMPATIBILITY.md)
- [Architecture](docs/public/ARCHITECTURE.md)
- [Security](docs/public/SECURITY.md)
- [Workspaces](docs/WORKSPACES.md)
- [Development](docs/public/DEVELOPMENT.md)
- [Dependencies](docs/public/DEPENDENCIES.md)
- [Usage and diagnostics](docs/public/USAGE.md)
- [Graphics setup](docs/public/GRAPHICS.md)
- [Contributing](CONTRIBUTING.md), [Security reports](SECURITY.md), [Changelog](CHANGELOG.md)

## Planned development

The feature set is frozen for this alpha. Managed inline multiline-paste composition, comprehensive bidirectional rendering, terminal-text UI Automation/screen-reader support, scientific/AI/ML integrations and executable macros remain [deferred proposals](docs/public/ROADMAP.md).

Windows 11 x64 is the current target; local evidence is from build 26300.10251. Other Windows builds, ARM64 and clean-machine deployment remain unqualified. Native multiline editing depends on the receiving application; the paste review dialog is the fallback. Search, capture and command output tools are bounded. Read [Compatibility](docs/public/COMPATIBILITY.md) before relying on a workflow. Build instructions do not establish bit-for-bit reproducibility.

## Screenshots

- [Main terminal](docs/screenshots/terminal.png)
- [Workspace with tabs and panes](docs/screenshots/workspace.png)
- [Command history and output comparison](docs/screenshots/comparison.png)
- [Protocol inspector](docs/screenshots/diagnostics.png)
- [Capture replay](docs/screenshots/replay.png)
- [Action palette](docs/screenshots/palette.png)

## Licence

MIT
