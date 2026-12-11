# 0014 — M10 hardening: bounded output, hygiene defaults, accessibility model, notices

Date: 2026-11-10

## Context
PLAN M10 asks for a logging audit, "no analytics; local crash logs only" and basic
accessibility before a wider release. The audit itself is `docs/security-audit.md` (findings,
residual risks, licence table, what the maintainer must decide). This record keeps the choices that
change how the app behaves or is built.

## Decisions
- **Output is bounded on every path.** SSH already had `OutputBuffer` (channel flow control).
  New: `Transport.OutputQueue`, a bounded hand-over with two ways to hold a producer back.
  `MoshSessionTransport` forwards its leg's output through it with `send`, which waits, so the
  SSH fallback keeps its flow control. `MoshTransport` uses `push` and reports congestion; a
  connected `MoshSession` then **drops incoming datagrams unread** until the consumer caught
  up (`MoshOptions.outputBacklogLimit`, 4 MiB). Mosh has no flow control, but it treats a
  dropped datagram as packet loss: unacknowledged state is sent again, so nothing is lost
  (test with a stalled consumer on the loopback server). Side effect accepted: silence is
  measured on authentic datagrams, so a session that is congested for seconds shows "No
  contact…". Datagrams waiting for the session actor are capped as well (`InboundBudget`).
- **Saved passwords follow their profile** on every save the app makes (delete, "Replace
  everything"), through a pure planner (`ProfilePasswordStore.orphanedProfileIDs`). Hand
  edits of config.toml do not prune: a typo in an id must not cost a password.
- **Pasteboard: plain copies.** OSC 52 writes are not local-only and do not expire, so
  Universal Clipboard works as for any copy. The gate is the profile's `clipboard_osc52`
  policy. No setting.
- **File protection** of Application Support is set explicitly to "until first user
  authentication" (the iOS default), not "complete": `sessions.json` is written while the app
  goes to the background.
- **`ITSAppUsesNonExemptEncryption = true`**, the conservative value: App Store Connect asks
  for the export-compliance answers. Whether an exemption applies is the maintainer's call at the
  first upload; no legal conclusion is drawn in the repository.
  (Changed on 2026-12-09: `true` without a compliance code is refused at upload. The key
  is now left out, which is what makes App Store Connect ask; `docs/security-audit.md`,
  section 7.)
  (Decided on 2026-12-11: the maintainer answered the questions in App Store Connect for
  the first build, and the key is set to `false` to match.)
- **Content-carrying values are redacted in descriptions and mirrors** (clipboard payloads,
  transcripts), like key material already was, although nothing logs: the rule is then
  enforced by the types and by `RedactionTests`, not by review.
- **VoiceOver model.** Key bar: one button per key, named from the key's *action* by
  `SessionKit.KeyBarAccessibility` (pure, tested), state as value and trait, changes
  announced. Terminal: a single element whose value is the last lines up to the cursor row
  (`TerminalAccessibility`), computed on demand; keyboard on activate, scrollback on the
  three-finger swipe. No per-cell elements, no live announcements of output: that is a
  screen-reader terminal, and out of scope for v1.
- **The key bar does not follow Dynamic Type.** One row of keys is the point of the bar.
  Everything else outside the terminal scales.
- **Text colours.** `Color.errorText` / `warningText` (darker in light mode) replace system red
  and orange for text; `UIColor.accentFill` replaces system blue behind white labels. System
  colours remain for dots, icons and fills.
- **Third-party notices are generated** (`Scripts/make-notices.sh`) from the licence files of
  the pinned versions and committed as `Support/ThirdPartyNotices.txt`; the script refuses an
  unknown package. Texts that no checkout contains are fetched once from the pinned upstream
  revision and kept with their SHA-256 (`Support/Licenses/`, `Vendor/ghostty-vt/LICENSES/`).
- **A privacy manifest for the app** (`Support/PrivacyInfo.xcprivacy`) is bundled by xtool.
  The packages' own manifests are not copied by an xtool build; an Xcode build includes them.

## Consequences
- After a dependency, font or libghostty-vt update: `Scripts/make-notices.sh`, commit the
  result. `--check` can run in CI.
- A new package fails `make-notices.sh` until it is added there with its licence.
- New UI text in red or orange should use the two text colours; new key bar actions need a
  case in `KeyBarAccessibility` (the compiler asks: the switch is exhaustive).
- None of the accessibility work has been heard on a device (MANUAL_TESTS M10).

## Status
The maintainer decided on 2026-11-10:
- Unicode-3.0 is accepted for `uucode` inside libghostty-vt.
- OSC 52 copies stay ordinary pasteboard copies (Universal Clipboard allowed, no expiry).
