# Architecture

Fano is a native Windows application. The UI thread owns windows and layout; each session has an ordered VT worker and a ConPTY reader/writer lifecycle. `libghostty-vt` owns terminal state and cell semantics. The renderer submits a consistent session snapshot through DirectWrite and Direct3D 11. DWM and DirectComposition provide the window surface and backdrop where supported.

Configuration is parsed into validated settings. Shells launch with explicit executable and argument vectors. Sessions own independent terminal and graphics state. Queues are bounded; shutdown cancels work before releasing objects it references.

Ordinary `fano.exe` constructs the VT engine with inline-image storage disabled. `fano-gfx.exe` adds application-owned image parsing, admission budgets, transactional replacement and session-local placements. Memory is reserved before decode or GPU creation; replacement retains rollback resources only until its transaction settles. GPU views remain alive through frame submission. On device recreation, eligible visible images are restored from retained CPU pixels.

Each graphics session admits 96 logical placement indices and can temporarily retain up to 32 rollback anchors during pending replacement, for a maximum of 128 physical anchors until settlement. The anchor count returns to the logical limit when transactions resolve. Image identifiers and placement state remain session-local.

When enabled, shell integration consumes the pinned VT engine's validated OSC 133 semantic-prompt events. Each session retains at most 128 records with tracked grid references; terminal scrollback remains the output store. OSC 7 working-directory state is associated with that session. Metadata is untrusted and causes no command execution or filesystem access.

Diagnostics are per-session bounded metadata/capture and optional metrics; the action palette dispatches registered terminal actions using stable session identifiers. A capture viewer owns a separate terminal/cache/renderer with no PTY or live-session pointers, discards generated responses and always disables graphics. Worker stacks reserve 1 MiB with 64 KiB initial commit through the native thread wrapper; this changes commitment behavior without claiming complete memory attribution. Workspace restore creates fresh independent shell processes and does not replay commands. Command text remains separately opt-in at the shell and receiver.
