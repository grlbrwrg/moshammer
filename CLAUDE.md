# CLAUDE.md

Moshammer: native iPhone SSH + Mosh terminal for driving coding agents inside Zellij. The build plan (milestones M0–M10, all implemented) is archived in `docs/history/PLAN.md`; its open items are device checks and release tasks.

## Environment
- Linux dev box. iOS builds and installs use **xtool** (`xtool dev`), not Xcode.
- You cannot see or operate the iPhone. Anything marked 📱 in `docs/history/PLAN.md` must be verified by the maintainer.
- macOS CI is manual-trigger only; don't depend on it for the normal loop.
- Swift comes from swiftly: run `. ~/.local/share/swiftly/env.sh` if `swift` is not on PATH. `docker` here is podman (`podman-compose`).

## Commands
- First time on a fresh clone: `Scripts/fetch-ghostty-vt.sh` (needs Zig 0.17; see `docs/ghostty-vt.md`)
- Build packages: `swift build`
- Test packages: `swift test`
- Test server: `docker compose -f docker/compose.yml up -d`
- Build + install app on device: `xtool dev` (only when the maintainer asks or a 📱 task is ready)
- Store build (TestFlight): the manual `TestFlight` workflow on the macOS runner; see `docs/release.md` (uploads only when the maintainer asks)

## Architecture rules
- Only `Sources/MoshammerApp` may import UIKit, SwiftUI, Speech, CoreText, or Security; wrap its sources in `#if canImport(UIKit)`.
- `TerminalCore`, `Transport`, `MoshKit`, `MoshammerConfig`, `KeyStore` must build and test on Linux.
- Terminal engine is libghostty-vt behind the `TerminalEngine` protocol (in `TerminalCore`, Linux-testable); rendering goes through `TerminalRenderer`; transports through `TerminalTransport`.
- Key bar, gestures, and shortcuts all use the shared action model in `TerminalCore`. Don't add parallel input paths.
- Config is TOML. The settings UI reads and writes the same file. Bump the schema version and add a migration for any breaking change.

## Licensing and dependencies
- Never open or copy code from GPL projects (mosh, Blink Shell) — including `.proto` files. MoshKit is our own implementation from the permissive sources listed in `docs/decisions/0002-mosh-own-implementation.md`, verified by interop tests; record the source of every wire rule in `docs/mosh-provenance.md`.
- Allowed licenses: MIT, Apache-2.0, BSD, zlib, OFL (fonts), and Unicode-3.0 (accepted for `uucode` inside libghostty-vt). Ask before adding any dependency; record the reason in `docs/decisions/`.

## Security
- Never log private keys, passphrases, passwords, session keys, or terminal content.
- No analytics or network calls other than the user's own SSH/Mosh connections.
- Host keys: trust on first use, hard fail on mismatch.
- Never honor OSC 52 clipboard read requests.

## Workflow
1. Pick the next unchecked task in `docs/history/PLAN.md`; mark it `[~]`.
2. Write tests first for package code; keep `swift test` green.
3. Mark tasks `[x]` when done. For 📱 tasks, add numbered device steps and expected results to `docs/MANUAL_TESTS.md` and mark them `[~]` until the maintainer confirms.
4. Record significant choices as short ADRs in `docs/decisions/NNNN-title.md` (context, decision, consequences).
5. Small, focused commits with descriptive messages.
6. Push to `main` with CI green. Keep going on Linux-verifiable work; stop only at 📱 gates and the cases below.
7. Stop and ask when: a choice changes scope in `docs/history/PLAN.md`, a dependency is needed, a test would require weakening security, or a milestone's "Done when" can't be met.
