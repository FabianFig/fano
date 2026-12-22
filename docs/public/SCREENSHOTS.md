# Documentation screenshots

All public screenshots in `docs/screenshots/` are captured from the published ordinary executable (`fano.exe`, inline graphics disabled) using harmless synthetic content. No mockups or simulated features represent Fano behavior.

## Capture environment guidelines

When refreshing screenshots:

1. Extract the published `fano-v0.1.0-alpha-windows-x64.zip` archive and verify its SHA-256 against `SHA256SUMS.txt`.
2. Use a neutral working directory (no personal usernames, machine names, private paths, or shell history) and an opaque background (`backdrop = "opaque"`, `background_opacity = 1.0`).
3. Confirm the target process ID, window handle, and active UI state before capturing; crop cleanly to Fano's window bounds.
4. Visually inspect every image for clipping, readability, background bleed-through, accurate labels, and unintended information before committing.

## Current screenshots

| File | Feature demonstrated | Notes |
| --- | --- | --- |
| `docs/screenshots/terminal.png` | Main terminal | Version output, directory listing, ripgrep search, ANSI colors and Unicode (ordinary `fano.exe`) |
| `docs/screenshots/workspace.png` | Tabs and split panes | Named tabs (`dev`, `checks`) and three populated split panes |
| `docs/screenshots/comparison.png` | Command output comparison | Bounded diff between two retained outputs using opt-in shell integration |
| `docs/screenshots/diagnostics.png` | Protocol inspector | Observed OSC, C0 and CSI sequence metadata (`Ctrl+Alt+Shift+U`) |
| `docs/screenshots/palette.png` | Action palette | Registered actions and effective keybindings (`Ctrl+Alt+Shift+F`) |
| `docs/screenshots/replay.png` | Isolated capture replay | Paused read-only `--view-capture` playback of a synthetic `.fanocap` recording |

Experimental inline graphics are excluded from the ordinary alpha screenshots because the `fano-gfx.exe` release package is not yet published.
