# Contributing

Moshammer has one maintainer. Bug reports and feature requests are welcome as issues. Pull
requests are welcome for fixes; for anything larger, open an issue first and wait for an OK,
so nobody writes code that cannot be merged.

## Rules that are not negotiable

- **No GPL code, read or copied.** `MoshKit` is an independent implementation of the Mosh
  protocol. Do not open the sources of mosh or Blink Shell (including `.proto` files) while
  working on it, and do not let a tool do so for you. Every wire rule has its source
  recorded in `docs/mosh-provenance.md`; a change to wire behaviour needs a new entry there
  and an interop test.
- **No new dependency without discussion.** Allowed licences: MIT, Apache-2.0, BSD, zlib,
  OFL for fonts, Unicode-3.0 inside libghostty-vt. The reason for each dependency is
  recorded in `docs/decisions/`.
- **Security.** Never log private keys, passphrases, passwords, session keys or terminal
  content. No analytics and no network calls other than the user's own connections. Host
  keys are trusted on first use and fail hard on a mismatch. OSC 52 clipboard reads are
  never honoured. A test must not weaken any of this.
- **Architecture.** Only `Sources/MoshammerApp` imports UIKit, SwiftUI, Speech, CoreText or
  Security, wrapped in `#if canImport(UIKit)`. Everything else builds and is tested on
  Linux. Key bar, gestures and shortcuts share one action model in `TerminalCore`. The
  config is TOML; a breaking change bumps the schema version and adds a migration.

## AI-assisted contributions

Allowed; much of this project was written with a coding agent, and `CLAUDE.md` holds the
instructions it worked under. You answer for what you submit: you have read it, it is
tested, and neither you nor your tool consulted GPL sources for it. Say so in the pull
request.

## Building and testing

Development happens on Linux. A Mac is not needed.

- Swift 6.4 (for example via [swiftly](https://www.swift.org/install/)).
- Once per clone: `Scripts/fetch-ghostty-vt.sh` (needs Zig 0.17; see `docs/ghostty-vt.md`).
- docker or podman with compose, for the test server.

```sh
swift build                                  # all packages (app sources are skipped on Linux)
swift test                                   # unit tests
docker compose -f docker/compose.yml up -d   # SSH + Mosh test server (see docker/README.md)
MOSHAMMER_INTEROP=1 swift test --no-parallel # also the tests against the test server
```

The app itself is built and installed with [xtool](https://github.com/xtool-org/xtool):
a one-time `xtool setup`, then `xtool dev` with an iPhone (iOS 26 or later, Developer Mode)
connected by USB. A free Apple ID is enough; such installs expire after seven days. The
full first-time steps are in `docs/MANUAL_TESTS.md` (M0).

Layout:

- `Sources/MoshammerApp`: the iOS app
- `Sources/TerminalCore`, `Transport`, `MoshKit`, `MoshammerConfig`, `KeyStore`, `SessionKit`: platform-independent packages
- `Vendor/`: libghostty-vt (fetched) and a patched copy of swift-nio-ssh
- `docs/decisions/`: one short record per significant choice; add one when you make one

## What a pull request must pass

1. `swift test` and the interop job are green in CI.
2. New package code comes with tests.
3. For anything the user sees or touches: say what you tried on a device or simulator, and
   add numbered steps with expected results to `docs/MANUAL_TESTS.md`. The maintainer runs
   the device checks before a release.
4. The description confirms the GPL rule above.
5. Small, focused commits with descriptive messages.

## Security problems

Not in a public issue; see [`SECURITY.md`](SECURITY.md).
