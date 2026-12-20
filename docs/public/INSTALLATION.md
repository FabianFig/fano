# Installation and configuration

Extract a portable archive and run its executable from the extracted directory. Keep `ghostty-vt.dll` beside it. The archive contains `default.toml` for portable use.

```powershell
Set-Location C:\path\to\fano
.\fano.exe --config .\default.toml
```

## Experimental graphics

The separate `fano-gfx.exe` build enables inline graphics only when its configuration opts in. The graphics archive includes `config/graphics-experimental.toml`:

```powershell
.\fano-gfx.exe --config .\config\graphics-experimental.toml --conpty inbox
```

Inbox ConPTY supports the tested iTerm2 inline-image path. Kitty graphics require a compatible preview ConPTY installed separately and selected with `--conpty preview`; it is not bundled with Fano. The ordinary `fano.exe` build keeps inline graphics disabled.

## Configuration

An explicit `--config` reads only that file; `--no-config` uses built-in defaults. Otherwise Fano loads `default.toml` beside the executable as a baseline, then **one** override: adjacent `config.toml` wins and stops lookup; otherwise `%APPDATA%\fano\config.toml`, then the legacy `%APPDATA%\terminal\config.toml` if the Fano file is absent. Only if nothing loaded does it try `config/default.toml` relative to the working directory. CLI options override the result. It never creates or migrates user configuration automatically. The distributed default documents the schema; portable archives carry the same file both beside the executable and at `config/default.toml` for documentation links.

Kitty configuration is not loaded directly. Preview the supported static subset without changing the source file:

```powershell
.\fano.exe --import-kitty .\kitty.conf --dry-run
```

Review the output and copy supported values into Fano's TOML configuration.

## Shell profiles

Built-in profiles cover PowerShell (`pwsh`), Command Prompt, Git Bash, MSYS2 Bash/Fish and WSL Bash/Fish. Profiles are available when the corresponding shell or distribution is installed. You can set a default profile or define executable paths and arguments in TOML.

## Shell integration

Command navigation is off by default. Enable it with:

```toml
[shell_integration]
enabled = true
```

Fano reads OSC 133 prompt, command-start and completion markers. OSC 7 working-directory reporting continues to work independently. Fish 4 emits prompt markers natively; source `shell-integration/fish/fano.fish` for command and working-directory markers. Earlier Fish versions use the same script for all markers. Bash users can source `shell-integration/bash/fano.bash`; it preserves existing prompt hooks, reports prompt and completion markers, uses PS0 for command-output boundaries on Bash 4.4+; older versions omit those boundaries, and no DEBUG trap is installed. For PowerShell, dot-source `shell-integration/powershell/fano.ps1` and run `Enable-FanoShellIntegration` in the current shell. These scripts are opt-in and do not edit shell configuration files. PowerShell requires PSReadLine and reports normalized success or failure as a 0/1 status, not an attributed native exit code. For example, `cmd.exe /c exit 7` reports status 1. Fano labels it as a reported status; it does not substitute a potentially stale `$LASTEXITCODE`.

Command-text reporting is separately opt-in and can expose secrets included in shell commands. Set `[shell_integration].command_text = true` in Fano and pass `-ReportCommandText` to `Enable-FanoShellIntegration` in PowerShell. For Fish, set the current shell variable `FANO_REPORT_COMMAND_TEXT=1` before sourcing the hook. PowerShell wraps the existing `PSConsoleHostReadLine` function to report its complete accepted line, preserving Enter bindings and validation; Fish uses its `fish_preexec` command argument. Neither captures input sent to terminal applications. Repeating `Enable-FanoShellIntegration -ReportCommandText` updates the option without stacking hooks; calling it without the switch disables future reports. Start a fresh shell when upgrading an already installed older hook. Reload Fano after changing its opt-in configuration; earlier unavailable command text is not recovered. Text is percent-encoded as OSC 133 `cmdline_url`, capped at 256 UTF-8 bytes per command, and retained only in bounded in-memory command records. Overlong commands still receive normal markers without text.

Use Ctrl+Alt+Up/Down to move between marked prompts, Ctrl+Alt+Home to return to the live view, and Ctrl+Alt+O to select the latest command output when the shell reports output boundaries. Ctrl+Shift+C copies the selection. Markers are shell-reported terminal output, not authenticated statements. Command records stay in memory, are limited to 128 per session and are discarded when the session closes or the terminal is reset. Command text is stored only when explicitly supplied by the shell through the terminal engine's semantic callback. Fano also records the monotonic counter interval between accepted command-start and completion markers; history inspection shows this observed interval when both timing samples are available, not authenticated process runtime.

Optional command marks can be enabled with `indicators = true` under `[shell_integration]`. They show running, successful, failed, and interrupted/unknown states using distinct shapes and theme palette colors. They use existing pane padding; narrow panes omit them instead of changing terminal cell geometry. To check them, enable both `enabled` and `indicators`, source the shell integration script in a test shell, then run `true`, `false`, and `sleep 3` (or equivalent commands in PowerShell). Scroll through the prompts, resize the window, split a pane, and repeat commands in each pane. Check that a narrow pane omits marks and an alternate-screen application hides them. Indicators are also hidden where retained command references are unavailable.

`Ctrl+Shift+H` opens session-local command history. Filter and select a record, press `Ctrl+Alt+Shift+I` to inspect metadata, and use `Ctrl+Alt+Shift+P` to expand or collapse a bounded output preview. From history, `Ctrl+Alt+Shift+E` exports output and `Ctrl+Alt+Shift+L` exports the complete retained command block as plain UTF-8. Existing destinations require confirmation. Incomplete or evicted output is rejected. To compare two outputs in the same session, select the first and press `Ctrl+Alt+Shift+A`, select the second, then press `Ctrl+Alt+Shift+D`. Comparison is limited to 64 KiB and 512 lines per output, with a 196,608 line-pair operation cap. `Ctrl+Alt+Shift+J` opens the bookmark list and `Ctrl+Alt+Shift+N` edits a selected label. Bookmarks use `Ctrl+Alt+Shift+M` for the viewport and `Ctrl+Alt+Shift+K` for the visible command. These records are volatile; historical commands are never executed. The inspection preview is a collapsible overlay view, not native scrollback folding. All filter characters remain available for typing.

The marker format follows the interoperable OSC 133 subset used by [Ghostty](https://ghostty.org/docs/features/shell-integration) and [Visual Studio Code](https://code.visualstudio.com/docs/terminal/shell-integration). Bash 4.4 and later uses `PS0` for the output-start boundary while preserving the prior `PS0` value and `PROMPT_COMMAND`; older Bash versions retain prompt and completion markers but do not have an output-start boundary. No Bash `DEBUG` trap is installed. PowerShell and Fish command-text reports are separately opt-in (`Enable-FanoShellIntegration -ReportCommandText` and `FANO_REPORT_COMMAND_TEXT=1`) and require `[shell_integration].command_text = true`; each report is limited to 256 UTF-8 bytes. Command strings can contain secrets, so enable reporting only in shells where storing the command in Fano's in-memory session history is acceptable.

## First-time shell setup

The archive's `shell-integration` directory contains all three hooks. Enabling the Fano receiver does not install a hook into the shell. Start with a trusted local copy of default.toml and set `[shell_integration] enabled = true`, leaving `command_text = false`. Launch with `--config` pointing at that copy.

In a PowerShell tab, from the extracted archive directory:

```powershell
. .\shell-integration\powershell\fano.ps1
Enable-FanoShellIntegration
Write-Output 'FANO_OK'
cmd.exe /c exit 7
```

If trusted downloaded scripts are blocked by execution policy, review the script and use `Unblock-File` on that specific file, or open a fresh shell with a process-only `-ExecutionPolicy Bypass`. Do not weaken machine/user policy globally. Fano does not make either change for you. For persistence, add the reviewed dot-source/Enable lines to your own PowerShell profile yourself; the portable path must remain valid.

For WSL Fish, translate the extracted Windows directory with `wslpath -u 'C:\path\to\fano'`, then run `source /mnt/c/path/to/fano/shell-integration/fish/fano.fish` in Fish. For Bash under WSL use `source /mnt/c/path/to/fano/shell-integration/bash/fano.bash`; in Git Bash the same Windows drive is normally `/c/path/to/fano`. Quote paths containing spaces. Do not use `fish --no-config` when checking native bracketed-paste editing: that suppresses standard initialization. Hook sourcing is per shell unless you explicitly add it to your shell configuration.

For command text, independently enable Fano's `command_text = true` **and** `Enable-FanoShellIntegration -ReportCommandText` in PowerShell, or `set -gx FANO_REPORT_COMMAND_TEXT 1` before sourcing the Fish hook. Both are required. Re-enable PowerShell without the switch, or `set -e FANO_REPORT_COMMAND_TEXT` in Fish, to stop future text reports. Bash emits markers but no command text. Use synthetic commands: command text can contain secrets. Disabled opt-ins never recover earlier text.

Bash 4.4+ uses PS0 for the output-start boundary and preserves existing prompt hooks without installing a DEBUG trap; older Bash only supplies prompt/completion markers. The earlier paragraph describing no Bash output boundary applies only to those older versions.

[Usage](USAGE.md) covers paste modes, diagnostics, command comparison and replay; [Graphics](GRAPHICS.md) covers optional setup. No shell, font, WSL distribution or PowerShell module is bundled.

