# PLAN.md — Native iOS terminal for agent work

> Archived: this is the plan the app was built from, kept for the record. Status marks are as of the archive date; open work is tracked in the issue tracker.

Name: **Moshammer**. A native iPhone SSH + Mosh terminal tuned for driving coding agents (Claude Code etc.) inside Zellij.

Status legend: `[ ]` todo · `[~]` in progress · `[x]` done · 📱 = needs on-device verification by the maintainer (agent cannot verify; write steps to `docs/MANUAL_TESTS.md`)

---

## 1. Scope

### In v1
- SSH and Mosh connections (Mosh with predictive local echo, added 2026-11-11)
- Key management: Ed25519 (generate/import, Keychain) and Secure Enclave ECDSA P-256 (generate only, non-exportable); app-level Face ID lock
- Several live connections at once, switchable in-app
- Always-on, configurable key bar: keys (Esc, Tab, `:`, arrows, Ctrl/Alt…), text macros (`/clear⏎`), key sequences (Zellij tab switching), sticky modifiers, paste, voice
- Scroll mode, fixed per host profile: mouse wheel events, configured key sequences (such as Alt+↑/↓), or local scrollback
- Configurable gesture actions: horizontal swipes, taps, long-press
- Tappable links (URL detection + OSC 8)
- Clipboard: OSC 52 (remote → iOS clipboard), paste from key bar (bracketed paste aware), and selecting text in the terminal to copy it
- Voice input via Apple Speech (SpeechAnalyzer, on-device), DE/EN toggle
- Fonts and color palettes: a few presets + custom
- Config: TOML file as source of truth, settings UI edits it, import/export to share configs
- Zellij integration: auto-attach command per profile, session picker via `zellij list-sessions`

### Platform
- iPhone only, deployment target iOS 26, built against the iOS 27 SDK (Xcode 27.1); test device runs iOS 27
- Dev on Linux with xtool; occasional macOS CI/Mac for Xcode-only tasks

### Explicit non-goals for v1
Push notifications · iPad layouts · local shell · port forwarding · agent forwarding · SFTP · RSA keys · iCloud sync · analytics

(Text selection was on this list until 2026-11-11; it is now an M7 task, ADR 0016.)

### Release posture
Personal use first, wider release later. Therefore from day one: no GPL code, no telemetry, nothing sensitive in logs.

---

## 2. Architecture

```
moshammer/
├─ Package.swift                 # SwiftPM, xtool-compatible
├─ xtool.yml                     # bundle id, Info.plist keys (mic, speech)
├─ Sources/
│  ├─ MoshammerApp/              # iOS app target (SwiftUI + UIKit). Thin.
│  ├─ CGhosttyVT/                # C target: vendored libghostty-vt headers + static archives (iOS arm64, Linux x86_64)
│  ├─ TerminalCore/              # TerminalEngine over libghostty-vt, action model, key/mouse encoding, scroll/gesture mapping
│  ├─ Transport/                 # TerminalTransport protocol + SSHTransport
│  ├─ MoshKit/                   # clean-room Mosh client: bootstrap, SSP, crypto, resume state
│  ├─ MoshammerConfig/           # TOML schema, versioning, migrations, presets
│  └─ KeyStore/                  # key gen/import/parse, KeyStore protocol (+ in-memory impl for tests)
├─ Tests/                        # all non-UI packages tested with `swift test` on Linux
├─ docker/                       # test server: openssh + mosh-server 1.4 + zellij
└─ docs/
   ├─ decisions/                 # ADRs, one per significant choice
   └─ MANUAL_TESTS.md            # device checklists per milestone
```

Rules:
- Only `MoshammerApp` may import UIKit, SwiftUI, Speech, CoreText, or Security/Secure Enclave. Everything else builds and tests on Linux. `MoshammerApp` sources are wrapped in `#if canImport(UIKit)` so `swift build`/`swift test` work on Linux.
- `TerminalEngine` protocol wraps libghostty-vt 1.0 (ADR 0001) and lives in `TerminalCore`, so terminal behaviour is unit-tested on Linux. The renderer is ours: CoreText first, behind a `TerminalRenderer` protocol.
- `TerminalTransport` protocol: `connect()`, `write(Data)`, `resize(cols:rows:)`, `AsyncStream<Data>` output, `AsyncStream<TransportState>` state. SSH and Mosh both implement it.

Candidate dependencies (confirm in M0, record in an ADR):
- libghostty-vt 1.0.0 (MIT) — terminal emulation core, vendored as static archives via `Scripts/fetch-ghostty-vt.sh` (official iOS archive; Linux archive built with Zig 0.17)
- Citadel / swift-nio-ssh (MIT/Apache) — SSH client, PTY, exec channels; verify Secure Enclave P-256 signing support
- swift-crypto (Apache) — crypto on Linux
- swift-crypto `CryptoExtras` (Apache) — raw AES block function for our own OCB3 (RFC 7253); CryptoSwift is the fallback
- swift-protobuf (Apache) — Mosh wire messages
- A TOML library that can both decode and encode on Linux and iOS (spike required)

---

## 3. Milestones

### M0 — Skeleton and toolchain
- [x] SwiftPM layout as above; app target builds and installs with `xtool dev`
- [x] Linux CI: `swift build` + `swift test` for all non-UI packages
- [x] Optional macOS CI job that builds the app target with Xcode (since 2026-12-09 the `build` job of the TestFlight workflow, ADR 0028)
- [x] `docker/` test server: OpenSSH, mosh-server 1.4, zellij; test user with a fixed authorized key; `docker compose up` documented
- [x] Pick TOML library (decode + encode, Linux + iOS) → ADR
- [x] 📱 Hello-world app runs on iPhone

**Done when:** CI is green, the app launches on device, the test server runs locally.

### M1 — Spike: SSH + libghostty-vt + CoreText renderer
- [x] `CGhosttyVT` target + fetch script; version assertion test; links on Linux and for iOS under xtool
- [x] `TerminalEngine` over libghostty-vt in `TerminalCore` (feed bytes, resize, render state with dirty rows, modes, pty replies), unit-tested on Linux
- [x] CoreText renderer in the app behind `TerminalRenderer`: dirty-row redraw on a display link, honouring synchronized output (render hold)
- [x] Minimal SSH connection (hardcoded host, Ed25519 key) feeding the engine
- [x] 📱 Evaluate with Claude Code inside Zellij: flicker, synchronized output (DEC mode 2026), emoji/wide chars, true color, throughput and battery while streaming
- [x] ADR: keep CoreText, or move to a Metal renderer (runtime-compiled shaders)

**Done when:** an ADR records the renderer decision with observed results.

### M2 — Host profiles, keys, SSH proper
- [x] `MoshammerConfig`: schema v1 with host profiles (name, host, port, user, transport ssh|mosh, key ref, startup command, inline scroll settings, key bar ref, theme ref)
- [x] `KeyStore`: Ed25519 generate, import OpenSSH private key (with passphrase), export public key in `authorized_keys` format
- [x] App: Keychain storage (device-unlock protected); Secure Enclave P-256 generation; copy/share public key
- [x] App-level lock: Face ID when the app opens or returns from background after a configurable timeout
- [x] Host key verification: trust on first use, show fingerprint, store known hosts, hard fail on mismatch with a clear screen
- [x] Password auth as fallback (not stored unless explicitly saved to Keychain)
- [x] Startup command per profile, default `zellij attach -c <name>`
- [x] 📱 Connect to the docker server and a real server with both key types

**Done when:** profiles persist, both key types authenticate, host keys are verified.

### M3 — Key bar and input
- [x] Action model in `TerminalCore` (shared by key bar, gestures, shortcuts):
  - `key` (with modifiers), `text` (literal string, optional ⏎), `sequence` (list of actions with optional delay), `modifier` (sticky Ctrl/Alt, tap once = one-shot, double tap = lock), `paste`, `voice`, `switchSession(next|prev|index)`, `openSessionPicker`, `zellijAction(name)` (sent as configured keys)
- [x] Key encoder: correct bytes for Ctrl/Alt/arrows/function keys, respecting application cursor mode
- [x] Key bar UI docked above the keyboard (ADR 0009), scrollable, multiple pages, always visible when the keyboard is up, also shown when the keyboard is hidden
- [x] Default preset "Claude Code + Zellij": Esc, Tab, Ctrl, Alt, `:`, `/`, arrows, `/clear⏎`, Zellij prev/next tab, paste, mic
- [x] Disable autocorrect, smart quotes, smart dashes, autocapitalization in the terminal input
- [x] Unit tests for every encoded key and macro
- [x] 📱 Drive Claude Code end to end using only the key bar and soft keyboard

**Done when:** a full Claude Code session is comfortable on the phone.

### M4 — Gestures, scrolling, links
- [x] Scroll mode per profile, one fixed mode with no automatic switching:
  - `wheel` → SGR wheel events
  - `keys` → configured key sequence (presets: arrows; PageUp/Down; Alt+↑/↓ only with a custom Zellij binding — stock Zellij uses it for pane focus, so Zellij profiles default to `wheel`)
  - `scrollback` → local libghostty scrollback (SSH only; Mosh has none)
  - configurable pixels-per-step and acceleration
- [x] Direction lock: commit early in each gesture to vertical (scroll) or horizontal (swipe action)
- [x] Configurable actions for: swipe left/right (1 and 2 fingers), single tap, double tap, two-finger tap, long-press
- [x] Defaults: horizontal swipe = Zellij prev/next tab; two-finger swipe = switch live connection
- [x] Links: regex URL detection on the grid + OSC 8 hyperlinks; tap opens in-app Safari view (configurable: system browser / copy)
- [x] 📱 Scroll Zellij scrollback, switch tabs by swiping, open links

**Done when:** scrolling and swiping feel natural without accidental triggers.

### M5 — Multiple live sessions and lifecycle
- [x] Session manager: N live connections, each with its own engine, transport, state
- [x] Switcher UI (strip or drawer) showing host, state, last activity
- [x] Zellij session picker: run `zellij list-sessions -n` over an exec channel, attach to choice or create new
- [x] Lifecycle: on background, persist what's needed; on foreground, reconnect SSH sessions and re-run startup command (re-attaches Zellij); clear connection-state UI
- [x] Network change handling (Wi-Fi ↔ cellular)
- [x] 📱 Three live sessions, background the app for 10 minutes, return, all usable within seconds

**Done when:** switching and recovering sessions is reliable.

### M6 — Mosh (own implementation, with predictive echo)
- [x] Own Swift client per ADR 0002: written from permissive sources (USENIX paper, `wandcs/mosh-client-rs` protocol contract, RFC 7253) with stock mosh-server 1.4 as black-box oracle; never open GPL mosh/Blink sources; keep `docs/mosh-provenance.md`
- [x] Receiver must only apply a diff whose base state it holds (known bug in other clients)
- [x] Bootstrap over SSH: run `mosh-server new -s -c 256 -l LANG=…`, parse `MOSH CONNECT <port> <key>`, close SSH
- [x] Crypto: own AES-128-OCB3 over `CryptoExtras` AES, validated against RFC 7253 vectors; nonce/direction handling, base64 key
- [x] Transport layer: UDP datagrams, fragmentation/reassembly, timestamps, RTT estimate, retransmit, heartbeat
- [x] SSP: user-input state (keystrokes, resize) and host-output state; apply host diffs by feeding escape bytes into the engine
- [x] Roaming: keep sending from new address after network change
- [x] Resume: persist key, port, sequence numbers and last state; resume after app suspension or kill while server session lives
- [x] Interop tests on Linux against mosh-server in docker (connect, type, resize, packet loss via `tc netem`, roaming via address change)
- [x] 📱 Mosh over cellular and via Tailscale; switch networks mid-session; kill and relaunch app
- [x] Receiver keeps its own copies of recent host screens and uses every frame the server sends, like the stock client (ADR 0019; before: every second frame of continuous output was dropped on links slower than a LAN). Foundation for predictive echo, which stays out of scope
- [x] 📱 Continuous output over cellular/Tailscale is smooth, bell and clipboard arrive once (MANUAL_TESTS "Mosh — continuous output")
- [x] Predictive local echo (ADR 0020, own design after the USENIX paper): typed characters, backspace and cursor left/right are shown at once on a slow link and taken back if the server disagrees; epochs keep passwords and command modes off the screen; `prediction = adaptive | always | never` in `[profiles.mosh]` per host, applied to open sessions
- [x] 📱 Typing over cellular/Tailscale feels immediate, nothing is shown at a password prompt, no wrong cells stay (MANUAL_TESTS "Mosh — predictive local echo")

**Done when:** Mosh sessions survive network switches and app restarts.

### M7 — Clipboard
- [x] OSC 52 set-clipboard → iOS pasteboard; per-profile setting: allow / ask / deny; never honor OSC 52 read requests
- [x] Paste action with bracketed paste when the remote app enabled it; confirm multi-line pastes (configurable)
- [x] 📱 Copy from Zellij copy mode / Neovim into iOS, paste back
- [x] 📱 Select text in the terminal and copy it: long-press a word, drag or use the two handles, Copy from the edit menu (ADR 0016; in code and tested where pure, device-unverified: MANUAL_TESTS "Text selection and copy")

### M8 — Voice input
- [x] SpeechAnalyzer on-device transcription, push-to-talk from key bar (tap to start, tap again or Done to stop; ADR 0012)
- [x] Language toggle DE/EN on the key bar, remembered per profile
- [x] Modes: review in an editable sheet before sending, or auto-send (with or without ⏎) (review is an editable field in the voice panel; ADR 0012)
- [x] Microphone and speech usage strings in `xtool.yml`; graceful handling of denied permissions and missing language assets (strings in `Support/Info.plist`, referenced by `xtool.yml`)
- [x] 📱 Dictate a Claude Code prompt in German and in English (`docs/MANUAL_TESTS.md` M8, steps 15–16)

### M9 — Config, settings UI, appearance
- [~] Settings UI for profiles, key bars, gesture maps, scroll maps, themes, all writing back to TOML
- [x] 📱 Open sessions follow the config: a saved or hand-edited key bar, gesture map, scroll setting, theme, voice or clipboard setting applies to running sessions without reconnecting (ADR 0013, change of 2026-11-11; MANUAL_TESTS "Live config refresh")
- [x] 📱 Configurable terminal menu: `[[menus]]` (built-in items, entries of your own with the action model, submenus), per-host `menu`, the ⋯ button's position / opacity / style, `open_menu` for a hidden button, Settings › Menus with an editor and live preview, live refresh (ADR 0018; MANUAL_TESTS "Terminal menu")
- [x] Schema version field + migrations; unknown keys preserved
- [~] Import/export a config (or a single key bar / theme) via share sheet and file picker
- [~] Bundle 2–3 OFL-licensed monospace fonts with Nerd Font glyphs; font size via pinch and settings
- [~] Palettes: a few presets + custom 16 colors, foreground, background, cursor
- [x] Validation with readable errors for hand-edited TOML
- [x] 📱 Config backup in the Keychain: survives deleting the app; restore prompt on the first launch without a config (ADR 0017; MANUAL_TESTS "Config backup and host sync")
- [x] 📱 Optional config sync with a file on a host: push, Check now (the app validates the host's file), review and Apply, conflict choices, pending push (ADR 0017)
- [x] 📱 Agent instructions for editing the config on a host: self-contained text with the schema reference, copied from Settings › Config sync (`docs/config-agent-guide.md`, generated)

### M10 — Hardening for wider release
- [x] Logging audit: no keys, passwords, or terminal content in logs (`docs/security-audit.md`; syslog spot check on device: MANUAL_TESTS M10)
- [x] No analytics; local crash logs only (network inventory, licences and notices, export-compliance key: `docs/security-audit.md`)
- [~] 📱 Basic accessibility (Dynamic Type for non-terminal UI, VoiceOver labels on the key bar): in code and tested where pure; needs the VoiceOver and text-size pass of MANUAL_TESTS M10
- [~] App icon as loose PNGs (xtool has no asset catalogs)
- [~] Paid developer account, TestFlight build (via macOS CI): the account is active since 2026-12-08; the archive builds on the macOS runner (ADR 0028, `docs/release.md`); signing and upload wait for the app record in App Store Connect (issue #21)

---

## 4. Testing strategy
- Packages: unit tests on Linux; Mosh and SSH interop tests against the docker server.
- App/UI: agent writes a checklist per milestone in `docs/MANUAL_TESTS.md`; the maintainer runs it on device and reports back.
- Golden tests for key encoding and config parsing.

## 5. Known risks
| Risk | Mitigation |
|---|---|
| Own renderer: CoreText perf, emoji/wide-char correctness | M1 spike measures on device; renderer behind protocol, Metal as fallback |
| libghostty-vt iOS archive untested under xtool's linker | Hello-world link in M0 before anything depends on it |
| Mosh complexity | Heavy Linux interop tests; prediction added only on top of an exact screen model (ADR 0019, 0020) and can be turned off per host |
| xtool limits (no asset catalogs, storyboards, compiled Metal) | Code-only UI; loose PNGs; runtime shader compile if ever needed |
| Free (throwaway) Apple ID: 7-day signing, xtool login via private APIs | Acceptable until TestFlight is needed |
| iOS kills background connections | Fast resume (Mosh) and auto re-attach (SSH + Zellij) |
| UDP blocked on some networks | Fall back to SSH automatically, show why |
