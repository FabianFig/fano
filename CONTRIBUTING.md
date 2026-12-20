# Contributing

Fano is an early Windows x64 alpha. Read [Development](docs/public/DEVELOPMENT.md), [Architecture](docs/public/ARCHITECTURE.md) and [Security](SECURITY.md). Discuss substantial changes before implementing them. Keep fixes small, preserve bounded resource use and explain changes to terminal semantics or process ownership.

For a defect, include `--version`, executable SHA-256, Windows build, shell/module versions, backend and a minimal synthetic reproduction with expected and actual behavior. Remove private paths, terminal output and secrets. Include the relevant tests and `zig fmt --check` / `git diff --check` results with a pull request. Changes to dependencies need exact provenance and licence review. Do not introduce automatic network behavior, command execution from terminal output or personal configuration changes.

Contributions are offered under the project's MIT licence. No response-time or support commitment is made for this alpha.
