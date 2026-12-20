# Workspaces

A workspace stores a declarative Fano layout and shell launch settings. Opening one creates fresh shell processes. It does not resume running programs or restore terminal output, scrollback, command history, bookmarks, shell memory, clipboard data, or captured process environments.

## Named workspaces

Press `Ctrl+Alt+Shift+Q` to open the workspace manager. Type to filter, use Up and Down to select, and press Enter to open a workspace. In the manager, `Ctrl+N` saves a new name, `Ctrl+U` updates the selected workspace, `Ctrl+R` renames it, `Ctrl+D` duplicates it, `Delete` removes it, and `Ctrl+O` opens a portable file. Updates and deletes ask for confirmation. Names are limited to 64 UTF-8 bytes and are checked for Windows filename restrictions and case-insensitive collisions.

Named files are stored in `%APPDATA%\fano\workspaces`. The library holds at most 128 entries. Fano writes workspace files through a temporary file and atomically replaces the destination. Malformed files are marked as invalid and do not prevent other entries from being opened. The command-line listing does not start a shell:

```powershell
fano.exe --list-workspaces
```

## Portable workspace files

When updating a named workspace with multiple windows, each manager action replaces only the invoking window's saved projection. Open the workspace in each window to update its other projections.

Press `Ctrl+Alt+Shift+W` to save the current window to a TOML file. After the native Save dialog, Fano attempts an atomic save without replacement and asks explicitly if the destination already exists. Use `Ctrl+O` in the manager to choose a portable file explicitly. Fano does not discover workspace files when entering a project directory.

Open and validate a file from the command line:

```powershell
fano.exe --workspace .\workspace.toml
fano.exe --validate-workspace .\workspace.toml
```

`--validate-workspace` parses and validates the file without creating a window or starting a shell. Relative working directories resolve against the workspace file's directory. A relative path for a WSL profile must resolve to a Windows directory that can be translated unambiguously into the WSL mount form. Windows drive paths map to `/mnt/<drive>` for WSL. MSYS `/c/...` paths map to Windows drive paths. WSL UNC paths and MSYS virtual roots without a known translation are rejected rather than guessed.

## Schema and limits

Schema version 1 uses `[workspace]`, `[[windows]]`, `[[tabs]]`, `[[panes]]`, `[[nodes]]`, and `[selection]`. The [development example](../examples/workspaces/development-split.toml) shows a split layout; [phase6-four-window.toml](../examples/workspaces/phase6-four-window.toml) shows four windows with a nested split.

Limits are 128 KiB per file, 4 windows, 16 tabs, 32 panes, 63 layout nodes, and depth 8. The file limit is inclusive: a 131,072-byte file is accepted and larger files are rejected before TOML parsing. Workspace and profile names are limited to 64 UTF-8 bytes, tab labels to 128 bytes, and working directories to 512 bytes. A window may not exceed the configured per-window tab limit or the process session and per-tab pane limits.

Fano validates the complete layout, profiles, session limits and Windows working directories before creating sessions. For a multi-window file, the selected window opens in the launching Fano process and each remaining window opens in a separate Fano process. Each process owns one native window and its own fresh sessions. Existing windows are left open. A shell that fails to start is shown as a failed pane. The launching window monitors native-window and PTY-worker initialization separately from process creation, reporting cumulative direct-child counts as started, partial/failed, pending or unknown after 30 seconds. These notifications do not establish shell prompt or profile-script readiness. Successfully started siblings remain independently usable and closable when another window fails. Restoration is not an all-process transaction; each sibling rereads the workspace path, so concurrent external modification can produce different snapshots.

## Trust and exclusions

Workspace files cannot run startup commands or apply environment overrides. Those fields are rejected during parsing. Opening, listing, duplicating, renaming, updating, deleting and validating a workspace never execute its contents. Startup commands and captured environments are not part of this schema.

Workspace storage does not contain terminal output, scrollback, command history, selection, bookmarks, authentication material or process state. Workspaces describe where to start new shells and how to arrange their panes.

## Storage and confirmation boundaries

Managed storage rejects pre-existing reparse points in its path components. Explicit portable files can reside behind a user-selected symlink or junction. Update/delete use content fingerprints; rename/duplicate preserve the selected name and fingerprint from the start of editing. Overwrite confirmation checks file identity, size and timestamps again after the prompt. A changed target cancels the operation. Cancellation or shutdown does not authorize a write.

These checks detect normal concurrent edits but are not an atomic filesystem transaction or a defense against an equally privileged hostile local process. The shared mutex coordinates Fano instances only. Temporary files use exclusive CREATE_NEW, then a same-directory replacement; a failed replacement preserves the destination. Rename can leave both definitions if removing the source fails. Filesystem calls remain synchronous and can stall on slow storage. Restoration failures never save back to the workspace.