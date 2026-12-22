# Third-party notices

Fano's MIT licence is in `LICENSE`. These third-party components retain their own licences; their notices accompany the portable archives.

- `libghostty-vt` 1.1.0, tag `vt-1.1.0`, commit `58deb5fb92503433c9da25047f9e7932b0ef1a2c`: MIT. The runtime DLL is acquired from the Ghostty release bundle. [Upstream licence](https://github.com/ghostty-org/ghostty/blob/vt-1.1.0/LICENSE).
- `tomlc17`, commit `93f6a3eedeaeba594cd6b8831222e1e036823142`: MIT. Its C source is compiled into Fano. [Upstream licence](https://github.com/cktan/tomlc17/blob/93f6a3eedeaeba594cd6b8831222e1e036823142/LICENSE).
- Zig 0.17.1 is a build-time tool, not a runtime dependency. Its archive contains the MIT/Expat licence and notices. [Upstream licence](https://github.com/ziglang/zig/blob/0.17.1/LICENSE).
- Windows inbox ConPTY and Windows system libraries are supplied by Windows and are not redistributed by Fano.
- The source test suite includes unmodified Noto Sans Arabic under SIL OFL 1.1. Its pinned provenance and complete licence are in `tests/fixtures/fonts/`; it is loaded privately by tests and excluded from portable application packages.
- Microsoft preview ConPTY is not included in source or portable archives. Fano does not grant permission to redistribute it.

## Code included in the pinned runtime and executable

The Ghostty release's [exact third-party inventory](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/deps/libghostty-vt-third-party.json) identifies linked Highway 1.2.0 (BSD-3-Clause option), simdutf 9.0.0 (MIT option), translate-c 2.0.0 (MIT), uucode 0.2.0 (MIT plus Unicode-3.0) and Wuffs 0.4.0-alpha.10 (MIT option). Their complete notices, including the uucode UTF-8 decoder attribution, are included in `licenses/`. The inventory is copied there as `ghostty-vt-third-party.json`; aro is build-only. These components are upstream DLL contents, not independently added Fano runtime DLLs.

Zig runtime/standard-library code is MIT. The C++ bridge links the pinned toolchain's LLVM libc++, libc++abi and unwind code (Apache-2.0 with LLVM exceptions and incorporated notices); the Windows GNU runtime includes mingw-w64 notices. Copies from the exact compiler bundle are in `licenses/`. The compiler itself is excluded from portable archives. Windows D3D11, DXGI, DirectWrite, DirectComposition, IMM32, DWM, UCRT and ConPTY are OS prerequisites and are not redistributed. No Visual C++ redistributable, font or codec DLL is bundled.

Project mascot/icon assets were supplied by the owner and approved for the earlier public source; the existing project MIT distribution treatment is retained. They are not runtime fonts. No private wallpaper or image is included. This statement is provenance from the project record, not independent trademark clearance.
