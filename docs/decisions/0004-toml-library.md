# 0004 — TOML library

Date: 2026-11-10

## Context
Config is TOML; the settings UI writes back to the same file (M9). We need decode and encode, a dynamic
document model (to keep unknown keys and run schema migrations), parse errors with line and column for
hand-edited files, Linux tests, and an iOS cross-build under xtool. Spike in the session scratchpad
(`toml-spike/`): Swift 6.4.2 on Linux, Swift 6 language mode. The sample config had nested tables,
`[[profiles]]`, `[[keybars.pages.buttons]]`, `"\u001b"`, `"/clear\n"`, unicode, ints, bools and an
unknown key. The test changed values through the dynamic model, re-encoded, re-parsed, and checked
equality and that the unknown key survived.

## Options considered
| Package (version) | License | Enc | Dynamic model | Errors | Spike result | Maintenance |
|---|---|---|---|---|---|---|
| **mattt/swift-toml 2.1.0** | MIT; bundled toml++ 3.4.0 MIT | yes | `TOMLValue` (Sendable enum), but no public parse or serialize for it: we add a ~60-line Codable `AnyTOML` wrapper | line+col, all 12 malformed probes caught | **all pass** | released 2026-10-27; CI covers Swift 6.0–6.4 on macOS and Linux; 0 open issues |
| stackotter/TOMLKit 0.7.2 (fork of LebJe/TOMLKit 0.6.0) | MIT; toml++ MIT | yes | `TOMLTable`/`TOMLArray` (reference types, not Sendable) | line+col | round trip passes; **`[[[x]]` aborts the process** (toml++ assert, also in release; LebJe#30). Type errors are reported as `keyNotFound` | fork with issues disabled; upstream inactive since 2025-01 |
| akira-toriyama/swift-toml-edit 3.0.1 | MIT, pure Swift | partial | lossless DOM; **preserves comments and formatting** | errors are line-only, and line 0 from `typedTree()` | edits byte-exact; cannot append new `[[x]]` elements (by design) | 1 star, single maintainer |
| dduan/TOMLDecoder 0.4.5 | MIT, pure Swift | **no** | read-only | yes | not built | active |
| bare-swift/swift-toml 0.2.0 | Apache-2.0 | yes | yes | yes | not built | 0 stars, written in one day, no conformance suite |
| gi8lino/SwiftTOMLEdit 0.2.1 | Apache-2.0 | yes | yes | ? | **binary XCFramework**, so no Linux or xtool build | new |
| jdfergason/swift-toml 1.0.0 | Apache-2.0 | no | — | — | — | dead since 2020 |

## Decision
Use **mattt/swift-toml**, pinned with
`.package(url: "https://github.com/mattt/swift-toml.git", exact: "2.1.0")` (revision `8227201`),
product `TOML`. It handles malformed input safely, passes the full toml-test suite for TOML 1.0 (its README says so; we did not re-run it), and has
good errors, e.g. `Invalid TOML syntax at line 6, column 8: … cannot redefine existing integer 'port'`.
It needs no C++ interop in our targets (a pure C bridge since 2.0), and it has no plugins or binary targets.

`MoshammerConfig` owns the `AnyTOML` dynamic tree. Read: parse to `AnyTOML`, migrate by `schema_version`,
then decode typed structs. Write: merge typed changes into the tree so unknown keys survive, then encode
with `.sortedKeys`. Keep the library behind `MoshammerConfig` so it can be swapped later.

**Comments are not preserved.** Of the libraries above, only swift-toml-edit preserves them, and it is
not mature enough to depend on. For v1, a settings-UI save rewrites the file canonically: sorted keys,
no comments, and the previous file copied to `config.toml.bak`. If the file has comments, the UI warns
before the first save. Hand-edits made only in the file are never rewritten.
Possible later step: a small in-house patcher that rewrites only the value token of changed scalar keys
and falls back to a canonical rewrite for structural changes (estimated 3–4 days with golden tests).

## Consequences
- New dependency: toml++ (MIT, ~18k-line header) compiled by SwiftPM as C++17. No other transitive dependencies.
- Output key order is alphabetical (`table` is a Swift `Dictionary`), not the order in the file.
- `TOMLDecoder`/`TOMLEncoder` are non-Sendable classes: create one per call. `TOMLValue` is Sendable.
- Our `AnyTOML` covers strings, integers, floats, bools, arrays and tables. Datetimes are not needed by the schema.
- **Unverified:** iOS cross-build under xtool, because the Darwin SDK is not installed yet. Risk is
  low to moderate. The manifest declares iOS 13+, the C++ target uses only libc++ headers, and the only
  Foundation APIs used are `Calendar` and `ISO8601DateFormatter`, for dates only. Swift Package Index
  lists iOS builds. Check this when the app target first builds with xtool (M0 hello-world).
- Runner-up: stackotter/TOMLKit, only if the abort is fixed upstream.
