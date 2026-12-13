# Security and privacy audit (M10)

Date: 2026-11-10. Scope: everything under `Sources/` (MoshammerApp, SessionKit, TerminalCore,
Transport, MoshKit, MoshammerConfig, KeyStore), the patch in `Vendor/swift-nio-ssh`, the
bundle (`xtool.yml`, `Support/`), and the licences of what ships. Rules audited against:
`CLAUDE.md` › Security and PLAN M10.

What could be checked on Linux was checked there (`swift test`, also with
`MOSHAMMER_INTEROP=1` against the docker server; `xtool dev build`). Nothing in this document
was verified on a device; the device checks are in `docs/MANUAL_TESTS.md`, "M10 — Hardening
checks".

Severity: **High** = secret or terminal content can leave the device or reach a log;
**Medium** = can be made to misbehave by a server or the network; **Low** = hygiene;
**Info** = no defect, recorded for the release.

## 1. Summary

No High finding. The code has no log statements at all, and the types that hold secrets were
redacted before this pass. Fixed in this pass:

| # | Severity | Finding | Fix |
|---|---|---|---|
| F1 | Medium | `MoshSessionTransport` copied its leg's output into an unbounded `AsyncStream`. For a Mosh profile on the SSH fallback this switched off the SSH flow control (`OutputBuffer`), so a fast producer (`cat` of a large file) could grow memory without limit when the terminal fell behind. | `Transport/OutputQueue.swift` (bounded, 1 MiB); the forwarding task waits in `send`, which stops it reading the leg. `Sources/SessionKit/Sessions/MoshSessionTransport.swift` |
| F2 | Medium | `MoshTransport.output` was an unbounded stream. | `MoshOptions.outputBacklogLimit` (4 MiB): above it a connected session drops incoming datagrams unread, which Mosh repairs as packet loss (the server repeats unacknowledged state). Test: `LoopbackTests.aStalledConsumerBoundsTheOutputAndLosesNothing`. `Sources/MoshKit/MoshSession.swift`, `MoshTransport.swift` |
| F3 | Low | Datagrams read from the UDP socket waited for the session actor in an unbounded stream; they are authenticated only when the actor decrypts them, so anyone who can reach the port could queue data. | `InboundBudget` (4 MiB of waiting datagrams; more are dropped). `Sources/MoshKit/MoshSession.swift` |
| F4 | Low | Saved passwords of profiles removed by "Replace everything" stayed in the Keychain, as did passwords typed and kept in memory. | `ProfilePasswordStore.orphanedProfileIDs` (pure, tested) and pruning in `AppModel.commit`; the import dialog says so. |
| F5 | Low | An exported `.toml` (host and user names in "Everything") stayed in `tmp/export` after the share sheet until the next export. | Removed when the sheet closes and at launch (`ExportFile.removeAll`). |
| F6 | Low | Types carrying terminal content printed it through default reflection (`TerminalClipboardWrite`, `VoiceTranscript`, `VoiceSendPlan`, `VoicePhase.review`, `ClipboardGate` and its results). Nothing logged them, but one `print("\(event)")` would have. | Redacted descriptions and mirrors (`Sources/SessionKit/Redaction.swift`, `TerminalEngine.swift`); `RedactionTests`. |
| F7 | Low | Licence texts missing from the tree: uucode's `LICENSE_unicode` and `LICENSE_Bjoern_Hoehrmann` (its release archive leaves them out), BoringSSL's and fiat-crypto's (swift-crypto vendors the code without them). No notices shipped in the app. | Texts added from the pinned revisions with SHA-256 (`Scripts/fetch-ghostty-vt.sh`, `Support/Licenses/`); `Scripts/make-notices.sh` → `Support/ThirdPartyNotices.txt`, bundled, shown under Settings › About › Licenses. |
| F8 | Low | Accessibility: key bar keys were announced by their glyphs; the terminal was invisible to VoiceOver; prompts over the terminal were not modal; toasts were silent; white on system blue (locked key, "↓ n lines") was about 3.7:1; red and orange text in light mode about 3.6:1 and 2.2:1. | Section 6. |
| F9 | Info | The password prompt said "used for this terminal screen only", but a typed password is kept in memory until the app ends. | Text corrected (`PasswordPromptView.swift`). |
| F10 | Info | No privacy manifest; no export-compliance key; the local network string named SSH only. | `Support/PrivacyInfo.xcprivacy`, `ITSAppUsesNonExemptEncryption` (`false` since 2026-12-11, section 7), `Support/Info.plist`. Sections 5 and 7. |

Left as they are, with reasons: section 8. Decisions for the maintainer: section 9.

## 2. Logging audit

Rule: never log private keys, passphrases, passwords, session keys or terminal content.
Dictation transcripts and clipboard payloads count as terminal content.

| Output path | Result |
|---|---|
| `print`, `debugPrint`, `dump`, `NSLog`, `os_log`, `Logger`, `import os`/`OSLog` | None in `Sources/` (ours) and none in `Vendor/swift-nio-ssh/Sources`. The patch (`moshammer.patch`, two small additive changes) adds no output and no `fatalError`/`precondition`. |
| `assert*`, `precondition*`, `fatalError` | `fatalError("init(coder:) is not supported")` in eight UIKit classes (unreachable, no interpolation); `precondition` in `Datagram.split` (our own constant) and in a test hook of `MoshCore`. None interpolates data. |
| Descriptions of secret-holding types | Redacted before this pass, with tests: `SecretBytes`, `SSHPrivateKey` (KeyStoreTests), `SSHPasswordProvider`, `SSHAuthMethod`, `SSHExecResult` (TransportStateTests), `MoshEndpoint`, `MoshSessionSnapshot` (BootstrapTests). New in this pass: F6. |
| Error texts (`userMessage`, `description`) | `TransportError`, `MoshError`, `OpenSSHKeyError`, `KeyStoreError`, `KeychainError`, `ProfileConnectionError`, `ZellijSessions`: fixed texts, host names, ports, fingerprints, exit codes, OS status codes. `MoshError.bootstrapFailed` carries the last line of `mosh-server`'s stderr (200 characters at most, lines with `MOSH CONNECT` removed; tested). `OpenSSHKeyError` is tested not to contain the passphrase. |
| Toasts, alerts, prompts | Paste confirmation and "Copied" toast: counts only. OSC 52 prompt: host and character count. Link alerts show the URL and the link's visible text: that is the point of the alert, on the user's own screen. Voice failure alerts: system error text, domain and code. |
| Config errors on screen | Paths, line and column, and the TOML parser's message. config.toml holds no secrets by design (keys and passwords are in the Keychain, profiles refer to a key by id), and unknown keys are reported by path, not by value. Judged fine. |
| Debug HUD | Frame times, byte rates, grid size, font, cursor position. No content. |
| Files | Section 4. `sessions.json`: profile id, startup command, Zellij session name, the *name* of the Mosh snapshot; tests pin the field list and that no key, host or port of a snapshot is in it. |
| VoiceOver | The terminal's accessibility value is the text around the cursor (section 6). It is built only when an assistive technology asks, and goes to the accessibility API, not to a log. |
| Test helpers | None are compiled into the app (`Tests/` only). `InMemorySecretStorage`, `InMemoryKeyStore` and `InMemoryConfigStorage` are in the library targets but hold their data in memory and print nothing. |

Check on a device: `idevicesyslog | grep -i moshammer` while connecting (MANUAL_TESTS).

## 3. Network: no analytics, local crash logs only

Everything in the app that opens a connection or hands a URL to the system:

| What | Where | When |
|---|---|---|
| SSH (TCP) to the profile's host | `Transport/SSHConnection.swift` (Network.framework through swift-nio-transport-services; BSD sockets on Linux) | The user opens a session, a session reconnects, the Zellij session list, the Mosh bootstrap |
| Mosh (UDP) to the same host | `MoshKit/Net/UDPLink.swift` | A Mosh session |
| DNS for those hosts | `getaddrinfo` in `MoshKit/Net/UDPLink.swift`, Network.framework for SSH | Same |
| Speech model download from Apple | `AssetInventory` in `Voice/VoiceRecognizer.swift`. Done by iOS, started only after the "Download the … speech model?" question (ADR 0012) | The user asks for dictation in a language without a model |
| Tapped link in `SFSafariViewController` or the browser/Mail | `TerminalViewController+Presentations.swift`, after `LinkOpenPolicy` (http, https, mailto only) | The user taps a link, per `app.link_open_mode` |
| Settings and Files deep links | `UIApplication.open` in `SettingsView.swift`, `TerminalViewController+Voice.swift` | The user taps the button |
| Share sheet | `ExportSupport.swift`, `KeysView.swift` (public key), `KeyExportView.swift` (encrypted private key, section 13) | The user shares |
| `NWPathMonitor` | `SessionTransports.swift` | Always; observes, sends nothing |
| SSH exec to the config sync host (ADR 0017) | `SessionKit/ConfigSync/ConfigSyncRemote.swift`, started by `Config/ConfigSyncController.swift` | Only with Config sync switched on (off by default): at launch and on return to the foreground (at most every 5 minutes), after a save, and on "Check now" |
| SSH exec to the hosts of a walk (ADR 0023, added 2026-11-29) | `SessionKit/Walking/SSHWalkingHost.swift`, opened by `Walking/WalkingSetup.swift` | Only with walking mode switched on (off by default): from the walk's start screen until the walk ends or the screen is left. Section 12 |

Not present anywhere in `Sources/`: `URLSession`, `URLRequest`, `NWConnection` (outside
swift-nio-transport-services), `WKWebView`, `CFNetwork`, StoreKit, MetricKit, CloudKit or
iCloud key-value storage, push or local notifications, background tasks beyond the two
seconds that flush pending writes (and, since ADR 0023, the `audio` background mode while a
walk runs: section 12), any analytics, advertising or crash-reporting SDK.
Dependencies are the Swift packages in `Package.resolved` and libghostty-vt; none of them
phones home (swift-nio and swift-nio-ssh only do what `Transport` asks).

**Crash logs.** The app has no crash reporter and adds none. A crash is recorded by iOS
(Settings › Privacy & Security › Analytics & Improvements › Analytics Data). Those reports
leave the device only through Apple's own channels and only if the user opted in to sharing
with developers (TestFlight feedback, App Store Connect); the app sends nothing itself.
Crash reports contain stack traces and register values, not the app's heap, but a register
can hold a pointer-sized piece of anything.

## 4. Storage

### Keychain

| Service | Accounts | Content | Removed when |
|---|---|---|---|
| `com.grlbrwrg.moshammer.keys` | `index.v1`, `key.<uuid>` | Key list (names, public keys); Ed25519 seed, P-256 scalar, or the Secure Enclave key's opaque handle | The key is deleted (index first, then the secret) |
| `com.grlbrwrg.moshammer.passwords` | `profile-password.<profile id>` | A login password the user chose to save | The profile is deleted or dropped by an import (F4) |
| `com.grlbrwrg.moshammer.mosh-sessions` | `mosh-session.<uuid>`, `mosh-sessions.index` | Mosh session key, server address, sequence numbers | The session is closed or ends; leftovers are pruned at launch (`MoshSnapshotStore.prune`) |
| `com.grlbrwrg.moshammer.config-backup` (ADR 0017, added 2026-11-11) | `config.v1`, `config-meta.v1`, `known-hosts.v1` | The canonical config.toml (host names, user names, macros; no secrets), its metadata, and the known hosts (public keys) | "Delete backup" in Settings › Import and export; replaced on every save |

The config backup uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (it is refreshed
when the app goes to the background, and holds no secret); it is deliberately **not**
removed with the app: that is its purpose. All other items: `kSecClassGenericPassword`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
`kSecAttrSynchronizable = false` (`Platform/KeychainSecretStorage.swift`). So: not readable
while the device is locked, never in iCloud Keychain, not restored to another device. Secure
Enclave keys are created with the same accessibility and `.privateKeyUsage`, without a
per-use biometric check (ADR 0003: the app lock is the gate).

### Files

| File | Where | Content | Protection |
|---|---|---|---|
| `config.toml`, `config.toml.bak` | Documents (visible in Files, by design) | Hosts, user names, key ids, key bars, themes. No secrets | iOS default (until first unlock); in device backups |
| `known_hosts.json` | Application Support | Host names, ports, public host keys, first-seen dates | `completeUntilFirstUserAuthentication`, set explicitly at launch (`AppModel.protectSupportFiles`); in backups (wanted: losing it would turn every host back into trust-on-first-use) |
| `sessions.json` | Application Support | Section 2 | Same. Not the stricter "complete" class: it is written on the way to the background, which can be after the device locked |
| `tmp/export/*.toml`, `tmp/export/id_*` | tmp | An export; an exported private key, encrypted (section 13) | Removed after sharing and at launch (F5); tmp is not backed up; the key file with complete file protection |
| `UserDefaults` | Preferences | One flag (`m2.spikeMigrated`) | — |

### Pasteboard

- **Writes** (OSC 52 after the profile's policy allowed it, "Copy URL", "Copy public key"):
  `UIPasteboard.general.string = …`, with no expiry and not local-only. Decision: an OSC 52
  copy behaves like a copy in any app, including Universal Clipboard to the user's Mac. That
  is what "copy in Neovim on the server, paste on the Mac" needs, and a copy that silently
  stayed on the phone or vanished after a minute would be the surprise. The cost: what a
  remote program copies is readable by other apps on paste and travels to the user's other
  devices. The gate for that is the per-profile policy (`ask` by default), not a pasteboard
  option. No setting was added.
- **Text selection** (added 2026-11-11, ADR 0016): Copy in the selection's menu, ⌘C, and
  the VoiceOver actions "Copy visible text" / "Copy last line" write terminal text the same
  way. These are the user's own copies, made by a tap on Copy, so the profile's
  `clipboard_osc52` policy (which governs what a *remote program* may write) is not asked.
  The selected text goes to the pasteboard and nowhere else: it is not logged, not kept
  after the copy, and the toast shows only its length. Selecting never writes to the
  transport.
- **Reads**: only on the paste key, "Paste from clipboard" in the key import and the config
  import; never in the background. OSC 52 read requests are never answered (the engine has no
  read callback).

## 5. What is on screen

- **App switcher.** `AppLockController` puts an opaque window (level `.alert + 1`) over the
  app on `willResignActive`, whether or not the lock is on. It covers every window of the
  app: the terminal, the voice panel with its review field, sheets, alerts, settings. A
  running dictation is stopped when the cover goes up. The system keyboard is not the app's
  window; with the review field focused its suggestion bar may hold dictated words. Whether
  iOS includes it in the snapshot must be seen on the device (MANUAL_TESTS M10, step 9).
- **Secure entry.** The login password (`PasswordPromptView`), the key passphrase
  (`KeyImportView`) and the export passphrase (`KeyExportView`) are `SecureField`s. An imported private key is never displayed, only
  "OpenSSH key, passphrase protected". Public keys and fingerprints are shown, as intended.
  The password field of the Zellij picker: checked, `SecureField`.
- **Usage strings** (`Support/Info.plist`): microphone, speech recognition, Face ID and local
  network say what the app does with each; the local network string now names Mosh too.
- **Privacy manifest** (`Support/PrivacyInfo.xcprivacy`, bundled): no tracking, no collected
  data, required-reason APIs of our own code (`UserDefaults` CA92.1, `systemUptime` 35F9.1).
  The packages' manifests (NIOPosix declares file timestamps, 0A2A.1) are resources of their
  targets; an xtool build does not copy them. A release built with Xcode on the macOS CI
  includes them; check the first upload's privacy report.

## 6. Accessibility (PLAN M10)

Done in code, to be confirmed with VoiceOver on a device (PLAN item stays `[~]`):

- **Key bar** (`Input/KeyBarView.swift`, names from `SessionKit/Accessibility/KeyBarAccessibility.swift`, tested):
  every key is a button named after its action ("Escape", "Control c", "Left arrow",
  "Colon", "Types /clear and presses Enter"); sticky modifiers are "Control, sticky
  modifier" with the value off / on for the next key / locked, the selected trait, a hint,
  and an announcement when the state changes; the mic key says "listening"; the page button
  says "Page 1 of 2" and announces the new page; the keyboard button says what it will do.
  A test asserts that every button of the preset key bars gets a name with letters in it.
- **Terminal** (`Terminal/TerminalView.swift`, `SessionKit/Accessibility/TerminalAccessibility.swift`):
  one element "Terminal, <session>", value = up to four lines of text ending at the cursor
  row (frames and padding skipped), read from the engine only when asked. Double tap shows
  the keyboard; a three-finger swipe scrolls the local scrollback by a screen; "Jump to the
  latest output" is a custom action. This is not a screen-reader terminal: new output is not
  announced and there is no review cursor.
- **Announcements**: toasts, session state changes of the session on screen, and the host
  key, password and clipboard prompts. The three prompts and the lock cover are modal for
  VoiceOver. The voice panel takes the VoiceOver cursor when it appears.
- **State is in text, not only colour**: session rows and the chip carry the state word; the
  dots repeat it. Checked: ⋯ menu, toolbar buttons (labels), session rows (combined element),
  badges (labelled).
- **Dynamic Type**: the SwiftUI screens use text styles throughout. Fixed sizes that remain:
  the terminal; the key bar (15 pt; one row of keys must stay one row, see the comment in
  `KeyBarView`) and its preview in the editor; the debug HUD; the decorative lock symbol.
  Changed to scale: the toast, the "↓ n lines" chip, the voice panel's buttons and status
  line, the Licenses text. The clipboard prompt's three buttons stack when they do not fit.
- **Contrast** (computed from the colour values, WCAG 2 formula):

  | Element | Before | After |
  |---|---|---|
  | Locked modifier key, white on fill | 3.7:1 (system blue) | 5.4:1 (`UIColor.accentFill`); the white border stays as a second cue |
  | "↓ n lines" chip, white on fill | about 3.7:1 | about 5.4:1 |
  | Armed modifier key, white on tint | 8.9:1 | unchanged |
  | Plain key, white on grey | 11:1 | unchanged |
  | Error text, light mode | 3.6:1 (system red on white) | about 6:1 (`Color.errorText`) |
  | Warning text, light mode | 2.2:1 (system orange on white) | about 5.5:1 (`Color.warningText`) |

  The state chip is primary text on the system material and was left alone.
- **Reduce Motion**: the only animations are two 0.2 s cross-fades (dimming, the status
  card), which is what Reduce Motion asks for in place of movement. Scroll momentum is the
  continuation of the user's own gesture and is kept.

## 7. Export compliance

`Support/Info.plist` sets `ITSAppUsesNonExemptEncryption` to **`false`** (since
2026-12-11; `true` until 2026-12-09, then no key until the maintainer had answered).

Facts: the app encrypts network traffic with standard, published algorithms (SSH as swift-nio-ssh
implements it: ECDH over Curve25519 and the NIST curves, Ed25519 and ECDSA signatures,
AES-128/256-GCM; Mosh: AES-128-OCB3; key files: bcrypt-pbkdf, AES-256-CTR/GCM). The implementations are not only
Apple's: swift-crypto bundles BoringSSL, and AES-OCB3, bcrypt and Blowfish are our own code.
The app's purpose is remote terminal access.

What the key does, by Apple's documentation and by what the first upload showed:

- **No key:** App Store Connect asks the export-compliance questions for every uploaded
  build; the build cannot be tested or released before they are answered.
- **`false`:** declares that the app uses no encryption or only encryption exempt from
  the documentation requirements; no questions.
- **`true`:** declares non-exempt encryption and goes with
  `ITSEncryptionExportComplianceCode`, a code Apple issues after reviewing documents
  uploaded in App Store Connect. `true` without the code was refused at upload
  ("Invalid Export Compliance Code", 2026-12-09); the earlier assumption here, that `true`
  alone makes App Store Connect ask, was wrong.

The key was left out for the first upload, so that the build waited for the maintainer's
answers and nothing shipped on an unexamined claim.

**Decided by the maintainer (2026-12-11):** the questions were answered in App Store
Connect for the first build (0.1.0, build 6), and App Store Connect records it as using no
non-exempt encryption. `Support/Info.plist` now says `false` to match, so later builds are
not asked again. This document records the declaration; it does not draw the legal
conclusion.

What stays with the maintainer:

- Apple's help page "Export compliance documentation for encryption" lists, for an app
  that "uses an industry standard algorithm, not provided within the Apple operating
  system", a French encryption declaration, required only when the app is distributed on
  the App Store in France; Apple's developer documentation adds that exempt use may call
  for a year-end self-classification report to the US BIS. Check both against the current
  pages before the app goes on sale, in particular when choosing the countries.
- The declaration covers the encryption the app has now (the facts above). A new
  algorithm or a new use of encryption means looking at the answer again before the next
  upload.

## 8. Left as it is

| Severity | Item | Why |
|---|---|---|
| Low | Passwords and passphrases are Swift `String`s (prompt field, `SessionSecrets`, `SSHPasswordProvider`, swift-nio-ssh's offer). They cannot be zeroed and may be copied by the runtime. | No API takes anything else (`SecureField`, NIOSSH). Key material uses `SecretBytes`, which is wiped. |
| Low | A typed, accepted password stays in memory until the app ends, so reconnects do not ask. | By design (`SessionSecrets`, since M5); the prompt now says so. Dropped when the server rejects it and when the profile leaves the config. |
| Low | The voice review field is a normal text view with autocorrection: iOS may learn dictated words into the keyboard's dictionary and show them as suggestions. | Autocorrection is the point of the review field. Dictating secrets is the user's call; `auto_send` modes bypass the field. |
| Low | Pasteboard exposure (section 4). | Decision recorded there. |
| Low | Keychain items survive deleting the app (iOS behaviour), including saved passwords and keys. | Wiping "on first launch" needs a marker outside the Keychain; losing that marker would destroy the user's keys. Not worth the risk. |
| Low | A profile removed or renamed by hand in config.toml leaves its saved password in the Keychain. | Pruning on hand edits would delete a password over a typo in an id. Only saves made by the app prune. The orphan is unreachable from the UI and deleted if a profile with that id is later removed in the app. |
| Low | A crash between deleting a key's index entry and its secret leaves the secret (`StorageBackedKeyStore.delete`). | Documented order: never a dangling index entry. Secret storage cannot be listed to sweep. |
| Low | The pump's write queue (`TerminalSessionPump`) is unbounded: user input and the terminal's replies to queries. | Bounded in practice by typing and by the paste size; replies are a few bytes per query, and a server that floods queries is throttled by the bounded output path. |
| Low | `MoshCore` holds up to 16 MiB of pending input and one instruction of up to 16 MiB. | Fixed caps, already in place. |
| Info | The SSH signer bridge blocks its event-loop thread while the key store signs (`SignerBridge` in `SSHConnection.swift`), bounded by the authentication timeout. Other connections on that thread wait. | By design: the library's signer hook is synchronous (ADR 0005). Signing takes milliseconds; there is no per-signature Face ID prompt. |
| Info | Under congestion (F2) a Mosh session shows "No contact…" although the network is fine, because dropped datagrams count as silence. | Only when the terminal cannot keep up for megabytes; the alternative is unbounded memory. |
| Info | Large Content Viewer is not installed on the key bar. | Its long-press recogniser competes with key repeat and page scrolling; untestable without a device. |
| Info | Voice transcript updates are not announced by VoiceOver while listening; the transcript label is readable by touch. | A live region that talks while the user dictates would be picked up by the microphone. |
| Info | One compiler warning in a test (`MoshSnapshotStoreTests.swift:112`, unnecessary `try`). | Not part of this pass. |

## 9. Licences

Allowed by `CLAUDE.md`: MIT, Apache-2.0, BSD, zlib, OFL (fonts).

| Component | Version | Licence | On the list | Text in the notices |
|---|---|---|---|---|
| libghostty-vt | 1.0.0 | MIT | yes | yes |
| Highway (in libghostty-vt) | 1.2.0 | Apache-2.0 OR BSD-3-Clause | yes | both |
| simdutf (in libghostty-vt) | 9.0.0 | Apache-2.0 OR MIT | yes | both |
| Wuffs (in libghostty-vt) | 0.4.0-alpha.10 | Apache-2.0 OR MIT | yes | both |
| translate_c (in libghostty-vt) | 2.0.0 | MIT | yes | yes |
| **uucode (in libghostty-vt)** | 0.2.0 | **MIT AND Unicode-3.0** (plus an MIT notice for Bjoern Hoehrmann's UTF-8 decoder) | **Unicode-3.0 is not on the list** | all three |
| swift-nio-ssh (vendored, patched) | 0.15.1 | Apache-2.0 | yes | yes; changes stated (§4b) in `MOSHAMMER_PATCH.md` and named in the notices |
| swift-nio | 2.105.0 | Apache-2.0 (NOTICE: MIT and BSD-3 parts) | yes | LICENSE + NOTICE |
| swift-nio-transport-services | 1.28.0 | Apache-2.0 | yes | yes |
| swift-crypto | 3.15.1 | Apache-2.0 | yes | LICENSE + NOTICE |
| BoringSSL (in swift-crypto) | rev. 0226f304 | Apache-2.0; fiat-crypto inside it Apache-2.0 (offered also as MIT or BSD-1-Clause) | yes | both, from `Support/Licenses/` |
| swift-asn1 | 1.7.4 | Apache-2.0 | yes | LICENSE + NOTICE |
| swift-collections, swift-atomics, swift-system | 1.7.5, 1.3.1, 1.8.1 | Apache-2.0 with the Swift runtime library exception | yes (Apache-2.0; the exception only widens it) | yes |
| swift-toml | 2.1.0 | MIT | yes | yes |
| toml++ (in swift-toml) | 3.4.0 | MIT | yes | from the header of `toml.hpp` |
| JetBrains Mono, IBM Plex Mono, Source Code Pro | see ADR 0013 | OFL-1.1 | yes | yes |
| Colour schemes (Dracula, Solarized, Gruvbox, Nord, Tokyo Night, Catppuccin) | — | MIT (Tokyo Night's terminal mapping: Apache-2.0) | yes | credited; colour values only, no files of the projects |

`aro` in libghostty-vt's manifest ("MIT AND Unicode-3.0") is marked `"use": "build"`: a build
tool, not in the archive.

`Scripts/make-notices.sh` fails when `Package.resolved` lists a package it does not cover or
when swift-crypto bundles another BoringSSL revision, and `--check` tells whether the
committed file is current. Run it after every dependency update.

## 10. For the maintainer to decide

1. **Unicode-3.0** (uucode's Unicode data tables inside libghostty-vt): accept it as an
   addition to the allowed list, or not ship libghostty-vt as built. It is a permissive
   licence (keep the notice, which the notices file now does). Open since M0
   (`docs/ghostty-vt.md`); flagged, not decided.
2. **Export compliance** (section 7): decided on 2026-12-11, `false`. Still to check
   before the app goes on sale: the French declaration and the year-end report named there.
3. **Pasteboard default** (section 4): Universal Clipboard stays on for OSC 52 copies. Say so
   if copies from a server should stay on the phone (`.localOnly`) or expire.
4. **Password pruning** (F4, section 8): saves made by the app prune, hand edits do not.
5. Still open from ADR 0013: CC BY 4.0 icon glyphs (Nerd Fonts). Unchanged by this pass.
6. **VoiceOver model for the terminal** (section 6): one element with the last lines is the
   M10 scope. Whether that is useful enough is a judgement for someone who uses VoiceOver.
7. **Walking mode, messages from a locked phone** (section 12, added 2026-11-29): whether
   `app.walking_read_back` should be on by default, so that every spoken message is repeated
   and can be cancelled before it reaches an agent.

## 11. Config backup and host sync (ADR 0017, added 2026-11-11)

Not verified on a device (MANUAL_TESTS "Config backup and host sync").

- **Backup.** The config is copied to the Keychain (table in section 4). It contains host
  names, user names, startup commands and macro text, no keys or passwords. New residual:
  deleting the app no longer removes these from the device; "Delete backup" does. Restoring
  goes through the same decoder and validation as the file. Known hosts are restored
  additively (a known host keeps its keys), so a restore cannot replace a trust decision.
- **Sync trust statement.** Whoever can write the file on the sync host can *propose* a
  config: other hosts, startup commands, key bar macros (text the user would send with one
  tap), clipboard and link rules, the app lock. Mitigations: nothing from the host is
  applied without the user's tap on a summary of the changes; the summary marks and lists
  first every change to connection fields, commands, clipboard, paste and link rules and the
  lock, and never cuts those lines; an invalid file is never applied; the sync's host, path
  and on/off state are stored outside config.toml, so a pulled file cannot enable or
  redirect the sync; a changed address of the sync host pauses the sync until confirmed.
  Residual (Medium, accepted by design): a user who taps Apply without reading accepts
  what the host proposed, including a macro that types a command.
- **What is transferred.** config.toml only, over the profile's SSH connection with the
  usual host key rules (known hosts only, no prompt; a changed key fails). Never keys,
  passwords, known hosts, or terminal content.
- **Commands run on the host** (exec channel, `sh -c`), in full:
  - read: `P=<path>; [ -e "$P" ] || exit 44; [ -f "$P" ] || exit 45; head -c 262145 -- "$P"`
  - write (content on stdin): `P=<path>; [ -d "$P" ] && exit 45; umask 077; T="$P.tmp.$$";
    D=$(dirname -- "$P") && mkdir -p -- "$D" && cat > "$T" && mv -f -- "$T" "$P" || { rm -f
    -- "$T"; exit 46; }`

  `<path>` is the user's path as one single-quoted word (`~/x` → `"$HOME"/'x'`); control
  characters and backslashes are refused before anything is sent (unit tests and an interop
  test with `$(…)`, backticks, quotes and spaces in the path). The file content travels on
  stdin, never in a command line. Output is capped at 256 KiB + 1 byte.
- **Logging.** Neither the config text nor remote output is logged or put into an error;
  failures carry the exit status only. The copied texts ("Copy issues", "Copy change
  summary", "Copy agent instructions", "Copy path") go to the general pasteboard on the
  user's tap, like other copies in the app; issues and summaries can contain host names.
- **No prompts above the lock cover.** The automatic checks start after the cover is gone
  and never ask for a password or a host key; they only change a status line and an
  indicator.


## 12. Walking mode (ADRs 0023–0027, added 2026-11-29)

Scope: `Sources/SessionKit/Walking`, `Sources/MoshammerApp/Walking`, what a walk uses of
`Sources/MoshammerApp/Voice` (the microphone feed, the recogniser) and
`Transport/SSHExecStream.swift`. Walking mode is off unless `app.walking_mode` is set.
Checked on Linux (`swift test`; `WalkingInteropTests` with `MOSHAMMER_INTEROP=1` against the
docker server). Nothing here was verified on a device (MANUAL_TESTS "Walking mode").

No High finding. Fixed in this pass:

| # | Severity | Finding | Fix |
|---|---|---|---|
| F11 | Medium | `SSHWalkingHost.stream` copied the chunks of a streamed command into an `AsyncThrowingStream` of its own, which buffers without limit. That switched off the flow control of `SSHExecStream`: a host that prints faster than the phone reads (a long conversation file, or a host that means harm) filled the phone's memory. Same kind as F1. | The stream fetches a chunk only when its consumer asks (`AsyncThrowingStream(unfolding:)`), so the command blocks in its write. Test: `WalkingInteropTests.aStreamThatIsNotReadHoldsTheCommandBack` (48 MiB, not read for four seconds: before the fix the command had finished). `Sources/SessionKit/Walking/SSHWalkingHost.swift` |
| F12 | Medium | A spoken message could be typed, with Enter after it, into an agent that was asking the user something. ADR 0024 says such a question is not answered by voice, but only the automatic opening of the microphone was held back: after the button, or with the agent's name, the message was sent. Enter in a question takes the answer that is marked, which for a permission question is usually "yes". What Claude Code does with the pasted text was not tried here. | `WalkingCoordinator.deliver` sends nothing to an agent whose status is `waiting`; the app says "… is waiting for you. Nothing was sent." Also checked before a message is read back, and again when it would go out. Tests: `nothingIsTypedIntoAnAgentThatAsksAQuestion`, `aQuestionThatComesUpWhileAMessageIsReadBackStopsIt`. |

- **Logging.** The searches of section 2 were run again over all of `Sources/`: no `print`,
  `NSLog`, `os_log`, `Logger` or file output. The walk has a list of its own
  (`WalkingLog`, shown by `WalkingDiagnostics`): in memory, at most 1500 lines, replaced
  when the next walk starts and gone when the app ends. It is never written to a file or
  to the system log; it leaves the app only through "Copy log", which puts it on the
  general pasteboard like other copies (section 4).
  - In it: what the recogniser heard of the user (tentative and final results), the names
    the user gave the agents, Zellij session and tab names, profile names, the audio
    route's port names (a headset's name is often its owner's), microphone levels as
    numbers, the recogniser's error texts, the app and iOS versions.
  - Not in it: what an agent said (its length only, `WalkingModel.describe`), what the
    recogniser hears while the app speaks (the number of words only: on the speaker these
    can be the agent's words), host addresses, keys, passwords.
  - Reasons for a failed side channel or a failed paste are neither spoken nor written
    down: they can quote the host's output.
- **Network.** One more SSH connection per host for the length of the walk
  (`SSHWalkingHost`), with the profile's key or password and with known hosts only
  (`TrustOnFirstUseVerifier` without a prompt: an unknown or changed host key fails). Row
  added to the table of section 3. Speech is recognised on the device (`SpeechAnalyzer`,
  the recogniser of dictation; its English model is downloaded by iOS only after the
  question on the start screen) and spoken by `AVSpeechSynthesizer`. Nothing else.
- **Commands run on the host** (exec channels without a PTY, through the login shell):
  - `zellij --session <s> action list-panes --all --json`
  - `zellij --session <s> action paste --pane-id terminal_<n> -- <text>`, then
    `… send-keys --pane-id terminal_<n> Enter`
  - two `sh` scripts of `ClaudeSessionCommands`: one prints which panes have a Claude Code,
    one follows them once a second until the channel closes.

  Every word is single-quoted. `<s>` comes from the profile's startup command, `<n>` is an
  integer parsed from Zellij's own list. `<text>` is the dictated message as one word after
  `--`, with control characters replaced by spaces, so speech cannot become shell syntax,
  an option or the end of a paste. In the scripts, only digits reach `eval`: a process id
  taken from a file name and a pane number taken from the environment, both checked with
  `case`; the session id and the status are cut down to `[0-9a-f-]` and `[a-z_]` and
  assigned by reference. The scripts read files of the login user only
  (`~/.claude/sessions/*.json`, `/proc/<pid>/environ` of those processes, the conversation
  file) and write nothing. The follower ends with its channel
  (`ZellijPaneCommands.tiedToInput`; the interop test checks that none is left).
- **What crosses the connection.** Whole lines of the conversation file that contain
  `"type":"assistant"`. Such a line can be the agent's reply, its thinking, or a tool call
  with the content of a file. They travel over the user's own SSH connection to the phone,
  where only the text of the agent's replies in the main conversation is used
  (`ClaudeFollowEvent.spokenText`) and the rest is dropped; a line over 4 MiB is dropped
  unread. Nothing is stored.
- **What the app holds while a walk runs:** up to eight utterances waiting to be spoken,
  each agent's words of its current turn and the last read-out (for "repeat"), the user's
  last message for the walk's screen, and the log above. All of it in memory, gone with
  the walk or the app.
- **Microphone** (ADR 0026). Open from the start of a walk to its end, and iOS shows its
  indicator for that long. Every buffer goes to `VoiceMicrophoneFeed.deliver`, which hands
  it to whoever listens at that moment and drops it otherwise. There are two listeners:
  the listening after a read-out or the button, and the recogniser that waits for "stop"
  while the app speaks (`app.walking_talk_over`: with headphones only, unless changed). No
  audio is written anywhere: there is no `AVAudioFile` or recorder in `Sources/`.
- **Lock screen.** Now Playing shows "Walking mode" and "Moshammer", never an agent's
  words. The walk's own screen shows the words being spoken and the user's last message; it
  is under the app's cover whenever the app is not active (section 5).
- **Storage.** Nothing new on disk or in the Keychain. The settings are in config.toml
  (`app.walking_*`); `app.walking_voices` holds Zellij session and tab names, which then
  are part of the config backup and of a config sync.
- **`docs/PRIVACY.md`** was compared with the code: its walking mode paragraph says what
  the app does.

Left as it is:

| Severity | Item | Why |
|---|---|---|
| Medium | During a walk the phone takes spoken messages while it is locked and while the app lock is on: in the seconds after a read-out, after the headphone button, and after the play/pause control on the lock screen. Whoever is within reach of the microphone or the lock screen can have text typed into a coding agent, which may act on it. | It is what the feature is. The walk is started by the user in the open app, shows as Now Playing and ends with "End". What limits the damage: F12, the agent's own permission rules, and `app.walking_read_back` with "cancel". For the maintainer to decide whether read-back should be the default. |
| Low | An agent's words are spoken on the phone's speaker when no headphones are connected, and after headphones disconnect. | By design (ADR 0023); whether a walk should pause when headphones go is an open device question. |
| Low | What an agent says in one turn waits in memory to be spoken, and is kept for "repeat", without a size limit; the list of events between the follower and the screen has none either. | Bounded by how fast an agent writes and, since F11, by how fast the phone parses. A host that floods valid reply lines can still grow it; a cap would cut off long replies, which ADR 0024 wants read in full. |
| Low | F12 goes by the status the host reports once a second: a message sent within about a second of a question appearing is still typed. | The status file is the only source; the gap is as long as the polling. |
| Info | The follower picks lines by the text `"type":"assistant"`, so a line of another kind that quotes it is sent to the phone too. | It is dropped there: only entries whose own type is `assistant` are used. |
| Info | The files the follower reads are not a documented interface of Claude Code (ADR 0024). | A changed layout breaks walking mode, not a security rule: an unknown status counts as working, so the microphone stays closed. |

## 13. Private key export (ADR 0030, added 2026-12-13)

Key detail › Export private key… writes a Keychain key (Ed25519, imported P-256) as an
OpenSSH private key file and hands it to the share sheet. Checked:

- **Only encrypted.** `KeyStore.exportOpenSSHPrivateKey(_:passphrase:)` is the only export
  and refuses an empty passphrase; the screen asks for one twice, at least 8 characters.
  aes256-ctr with bcrypt (random 16-byte salt, 64 rounds), as ssh-keygen writes it; tests
  compare a fixture byte for byte with ssh-keygen's file and let ssh-keygen open an export.
  The unencrypted `OpenSSHPrivateKey.serialize(_:comment:)` is used by tests only.
- **The owner first.** Face ID or the passcode (`AppLockController.confirmOwner`) before
  the screen opens, also with the app lock off; without a device passcode nothing is asked
  (the same rule as the app lock). The cover stays away while that prompt is up.
- **Secure Enclave keys** cannot be exported: `notExportable`, and no button.
- **No trace.** The key and the file are never shown, logged or put on the pasteboard. The
  file is written to `tmp/export` with `.completeFileProtection` and removed when the share
  sheet closes and at launch. The decrypted key bytes are wiped after encryption
  (`SecretBytes`, `secureZero`); the passphrase is a Swift string and cannot be.

Left as it is:

| Severity | Item | Why |
|---|---|---|
| Low | A weak passphrase can be guessed offline by whoever gets the file. | bcrypt with 64 rounds slows it; the screen asks for a long one. A strength meter would guess at what is strong. |
| Info | Where the file goes after the share sheet (iCloud Drive, mail, AirDrop) is up to the user. | That is the purpose; the file is encrypted wherever it lands. |

