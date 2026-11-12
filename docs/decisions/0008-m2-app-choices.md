# 0008 — M2 app choices: config location, password fallback, lock semantics

Date: 2026-11-10

## Context
M2 replaces the spike's connect form with config-backed profiles, a Keys screen, password sign-in and the app lock. Several behaviours were open.

## Decisions
- **Config location:** `Documents/config.toml`, with `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`, so the file is visible and editable in the Files app (PLAN: "TOML file as source of truth"). Known hosts stay in `Application Support/known_hosts.json`; keys and passwords in the Keychain. The app writes the default config on first launch so the folder is not empty.
- **Broken or newer file:** never overwritten. The error screen offers Retry or "Open defaults", and with the defaults open every save is refused. Hand edits are picked up when the app becomes active (not while a terminal is open) and before each save.
- **`app.lock_enabled`:** new optional boolean (default `true`) to turn the lock off. Additive, so no schema bump.
- **Profile ids** are fixed after creation: saved passwords and `default_profile` refer to them.
- **Deleting a key** first switches the profiles that use it to password sign-in, so the config never names a missing key. The config is loaded without checking key ids (a hand-edited unknown id shows as "Key missing" and fails at connect with a clear message).
- **Password sign-in:** auth methods are `[key, password]` for key profiles and `[password]` otherwise. Transport tries them in order and only calls the password provider when the server offers password auth, so the prompt appears only after the key was refused. The provider returns, in this order: a typed password already accepted on this terminal screen (so Reconnect does not ask again), the saved password, or the prompt's answer. One password attempt per connection; a rejected saved password is not offered again on that screen. A password is written to the Keychain (service `com.grlbrwrg.moshammer.passwords`, account `profile-password.<id>`) only with "Save in Keychain" ticked, and only after the server accepted it.
- **Lock:** rules live in `SessionKit.AppLockMachine` (pure, tested). Locked at launch; locked again after `lock_timeout_seconds` in the background (0 = always); merely inactive never locks. The prompt appears automatically once per lock; after a failure the user taps Unlock. The cover is shown whenever the app is inactive or locked, even with the lock off, and is a separate window above sheets. Without a device passcode the lock is off. Locking does not close connections (the M1 rule "background closes the SSH connection" still applies until M5).
- **Navigation:** the terminal replaces the home stack while a session is open (as in the spike) rather than being pushed onto it: no back-swipe competing with terminal gestures, and the structure already verified on device stays.

## Consequences
- `SessionKit` now depends on `MoshammerConfig`.
- Secure Enclave keys carry no per-use biometric check (ADR 0003); the app lock is the gate.
- Not done yet: Mosh from a profile, `default_profile` auto-open, private key export, theme/key bar/gesture consumption in the terminal.
