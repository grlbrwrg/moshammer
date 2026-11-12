# Moshammer

A native iPhone SSH + Mosh terminal for driving coding agents (Claude Code etc.) inside Zellij. Developed on Linux and built for iOS with [xtool](https://github.com/xtool-org/xtool). Plan: `docs/history/PLAN.md`. Decisions: `docs/decisions/`.

## Prerequisites

- Linux with Swift 6.4 (e.g. via swiftly: `. ~/.local/share/swiftly/env.sh`)
- For the iOS app: xtool, a one-time `xtool setup` with Xcode 27.1's `.xip`, and an iPhone on iOS 26+ in Developer Mode. Full steps: `docs/MANUAL_TESTS.md` (M0).
- For the test server: docker or podman with compose.

## Commands

```sh
swift build                                # build all packages (app sources are skipped on Linux)
swift test                                 # run unit tests
docker compose -f docker/compose.yml up -d # start the SSH/Mosh test server
xtool dev                                  # build, sign and install the app on a USB-connected iPhone
```

## Layout

- `Sources/MoshammerApp` — the iOS app (SwiftUI/UIKit, `#if canImport(UIKit)`)
- `Sources/TerminalCore`, `Transport`, `MoshKit`, `MoshammerConfig`, `KeyStore` — platform-independent packages, tested on Linux
- `docs/config.md` — the config file; `docs/config-agent-guide.md` — the instructions the app copies for a coding agent that edits the config on a host (generated, ADR 0017)
- `xtool.yml`, `Support/Info.plist` — bundle ID and Info.plist keys for xtool
- `.github/workflows/ci.yml` — Linux build + test on every push; macOS app build on manual trigger

## Licence

Moshammer is released under the [MIT License](LICENSE). The licences of everything
bundled with the app are in `Support/ThirdPartyNotices.txt` (shown in the app under
Settings › About › Licenses) and next to the fonts in `Support/Fonts/`.

`Vendor/swift-nio-ssh` is a copy of apple/swift-nio-ssh (Apache-2.0) with two additive
changes, marked `MOSHAMMER PATCH` in the source and described in
[`Vendor/swift-nio-ssh/MOSHAMMER_PATCH.md`](Vendor/swift-nio-ssh/MOSHAMMER_PATCH.md).

### Mosh: an independent implementation

`MoshKit` speaks the Mosh protocol but contains no code from the Mosh project or from any
other GPL-licensed software, and none was read to write it (source, headers and `.proto`
files included). It was written from the published paper, permissively licensed sources and
observation of the stock `mosh-server` on the wire. Where every wire rule comes from is
recorded in [`docs/mosh-provenance.md`](docs/mosh-provenance.md); the sources allowed are
listed in [`docs/decisions/0002-mosh-own-implementation.md`](docs/decisions/0002-mosh-own-implementation.md).
Contributions to `MoshKit` must keep to this rule.
