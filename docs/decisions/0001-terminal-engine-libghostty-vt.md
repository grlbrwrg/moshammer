# 0001 — Terminal engine: libghostty-vt with our own CoreText renderer

Date: 2026-11-10

## Context
The plan assumed SwiftTerm. Its `Package.swift` excludes the iOS sources whenever the build host is Linux, so it cannot be used unmodified with xtool. libghostty-vt 1.0.0 (MIT, stable C ABI, libc only) shipped on 2026-11-06 and publishes an iOS arm64 static archive that is usable from Linux.

## Decision
- Use libghostty-vt 1.0.0 as the terminal core, wrapped by `TerminalEngine` in `TerminalCore`.
- Vendor static archives through a pinned, checksum-verified fetch script and a C target `CGhosttyVT` (binary XCFrameworks do not resolve in SwiftPM on Linux).
- Write our own renderer. Start with CoreText behind `TerminalRenderer`; M1 measures on device and decides whether Metal is needed.

## Consequences
- Terminal behaviour, key, mouse and paste encoding are unit-testable on Linux.
- Rendering, font fallback, IME and URL auto-detection are ours to build.
- The Linux archive needs Zig 0.17 to build; the iOS archive under xtool's linker is unproven until the M0 link test.
