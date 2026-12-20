# Usage

## Discover actions

Ctrl+Alt+Shift+F opens the action palette. Type part of an action name, move with arrows and press Enter; Escape cancels. The palette shows availability and effective shortcuts. `fano.exe --list-keybindings --config .\default.toml` prints overrides without opening a window. Ctrl+Shift+P chooses an installed shell profile.

Ctrl+Shift+T creates a tab; Ctrl+Shift+O splits top/bottom and Ctrl+Shift+E splits left/right. Alt+Shift+arrows changes pane focus. Ctrl+Shift+W closes a pane, Ctrl+Shift+M maximizes it within the tab, and Ctrl+Tab cycles tabs. Ctrl+Shift+F opens bounded scrollback search. Ctrl+Shift+R validates and reloads configuration.

## Command history and workspaces

Enable the receiver and source the appropriate [shell hook](INSTALLATION.md#shell-integration). Ctrl+Shift+H opens the session's 128-record volatile history. Ctrl+Alt+Shift+I inspects a selected record; Ctrl+Alt+Shift+P toggles retained output preview. Within inspection, Ctrl+Alt+Shift+W opens the complete captured directory. Mark one history item with Ctrl+Alt+Shift+A and compare another with Ctrl+Alt+Shift+D. Comparisons admit at most 64 KiB and 512 lines per output. Eviction or ConPTY resize can make tracked output unavailable; metadata is retained without inventing replacement text.

Ctrl+Alt+Shift+Q opens the workspace manager; Ctrl+Alt+Shift+W outside inspection saves a portable layout. `--validate-workspace examples/workspaces/development-split.toml` is read-only; `--workspace <file>` creates fresh shells. Restore never replays commands. Read [Workspaces](../WORKSPACES.md) for the schema, limits and independent multi-window startup behavior.

## Paste

Set `[input] paste_mode = "review"` to use negotiated native multiline editing or hold multiline text in Fano's editable review dialog. Auto (default) and Direct preserve existing application negotiation; unbracketed newlines may execute immediately. Per-profile `paste_mode` overrides the global mode. Use a named `--profile` for overrides; ad-hoc `--shell` changes profile identity.

In review, Escape discards; Shift+Enter inserts a newline; arrows/Home/End/Backspace/Delete edit; Ctrl+A selects all. Enter on the normal screen sends the block and adds a final Enter if needed. Alternate-screen delivery adds no Enter. Input is limited to 64 KiB UTF-8; the preview shows a bounded 2 KiB excerpt with navigation. A too-small view blocks submission. Focus/session/screen/reload changes cancel local review. Native editor buffers already delivered remain application-owned. Custom application clipboard bindings bypass Fano's paste action and its admission policy. Keep the independent `[security]` warning/confirmation settings enabled for normal use.

## Diagnostics and recording

Ctrl+Alt+Shift+U toggles the protocol inspector. It describes observed sequence metadata, not general engine acceptance, and retains 256 events per session. Use palette actions `toggle_metrics` and `copy_diagnostic_report` for optional timing/resource data. CPU frame/present-call timings are not display latency; GPU reservation counters are not measured residency.

Use palette actions `start_capture`, `stop_capture`, `save_capture` and `discard_capture` for explicit raw output/resize recording. Limits: 512 KiB, 4,096 records or 60 seconds. Unsaved captures are cleared on session close. **Recordings are not redacted and can contain secrets.** They do not separately read keyboard input, environment or clipboard.

```powershell
.\fano.exe --replay-capture .\synthetic.fanocap
.\fano.exe --view-capture .\synthetic.fanocap
```

Replay is isolated, starts from a blank engine, discards responses and has no shell/PTY; graphics are always disabled. Viewer starts paused: Space plays, Left/Right seeks one record, PgUp/PgDn seeks 100, Home/End restarts/seeks last, +/- changes speed and Ctrl+W closes. Recorded grid sizes remain intact while window resizing clips the view. No pre-capture screen, theme or silent tail is reconstructed.
