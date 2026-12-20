# Security boundaries

Terminal output is untrusted input. Local programs, remote shells and logs can send control sequences, including image protocols.

Ordinary `fano.exe` hard-disables inline graphics in the VT engine. Runtime settings cannot enable it. `fano-gfx.exe` is separate and requires `[graphics] enabled = true`. The graphics parser rejects Kitty file, temporary-file and shared-memory media.

Graphics admission is bounded. The current policy limits an image to 4096 pixels per dimension, decoded data to 64 MiB, encoded payloads to 24 MiB, compressed data to 16 MiB, pending transfers to four per session and pending encoded data to 24 MiB per session. Default accounting limits are 96 MiB CPU and GPU per session and 128 MiB CPU / 96 MiB GPU per process. Admission reserves resources before decode or GPU creation; failed transactions release reservations and rollback resources.

Each session has 96 logical placement indices. Pending keyed replacements may retain up to 32 temporary rollback anchors, for up to 128 physical anchors until settlement. Cleanup returns physical occupancy to the logical limit. Image identifiers and placements are isolated by session.

Graphics replies use a bounded, ordered response queue and are admitted atomically to the PTY input path. Do not enable the experimental graphics build for untrusted terminal output if these limits and compatibility constraints are unsuitable.

Paste checks and hyperlink scheme validation reduce accidental activation; they do not make shell commands or links safe. Review content before running it.

## Diagnostics, workspaces and privacy

Inspector histories contain bounded sequence metadata; opening an inspector does not authorize raw capture. Raw output recording is an independent explicit action and is not redacted. It can contain secrets printed by a program. Saved replay starts from a blank isolated engine, has no shell or external-effect callbacks and always disables graphics. Unsaved data is zeroed on discard/close.

Shell command-text retention requires both receiver and hook opt-ins; command markers and cwd are untrusted. Workspace files are declarative fresh-session layouts, reject startup commands/environment overrides and never resume historical command strings. Search and comparison stop at explicit resource/work limits. Native multiline editing is negotiation, not a security boundary; application-owned clipboard shortcuts do not pass through Fano paste review.

Security-sensitive reports use the instructions in [SECURITY.md](../../SECURITY.md). No private contact address or support commitment is invented for this alpha.
