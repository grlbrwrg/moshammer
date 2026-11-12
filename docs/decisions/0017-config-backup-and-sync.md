# 0017 — Config durability: Keychain backup, optional host sync, agent instructions

Date: 2026-11-11

## Context
The maintainer asked: "Can we make it easier to store and edit config files? Ideally they survive
phone reinstalls and can be easily adjusted by an agent." config.toml lives in the app's
Documents folder (ADR 0008), which iOS deletes with the app. iCloud is not available (free
signing; iCloud sync is a PLAN non-goal). Decisions taken with him:

1. A backup of the config in the Keychain, always on, plus an **optional** sync with a file
   on one of his hosts ("host sync should be optional with some prompt instructions so users
   know how to do it").
2. When the file on the host has changed, the app **shows** the changes and applies them
   after one tap, never silently.
3. No tool to install on the host ("I don't want local installs, just the agent
   instructions"; "The validator can live in the app"). An earlier draft of this work had a
   `moshammer-config` command line tool; it was removed before it shipped.

## Decisions

### Keychain backup (always on)
- After every successful save and every accepted load of a valid file, the canonical TOML
  goes into the Keychain: service `com.grlbrwrg.moshammer.config-backup`, generic password,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not synchronizable. Accounts:
  `config.v1` (the text), `config-meta.v1` (saved-at, app version, counts, SHA-256, size),
  `known-hosts.v1` (the known hosts file: public host keys). "After first unlock" rather
  than "when unlocked" because the copy is also refreshed when the app goes to the
  background, which can be after the device locked; it holds no secret.
- Keychain items survive deleting the app (already noted in the audit). At launch with **no**
  config.toml and a backup, the app shows "Restore your Moshammer settings?" (date, hosts,
  key bars, themes) with Restore / Start fresh. Restore writes config.toml through
  `ConfigStore.save` (validated) and merges the known hosts. Start fresh writes the defaults
  and keeps the old copy until the first save (a flag in UserDefaults; a plain load does not
  replace a held copy). A copy that does not validate (other schema) shows its issues and
  can be saved as `config.restored.toml`.
- Known hosts are restored additively: a host this installation already knows keeps exactly
  its keys. A restore can therefore never replace or widen an existing trust decision.
- A config over 256 KiB is not backed up (a note in Settings). Settings › Import and export
  has "Backup in Keychain": last backup, Restore backup… (replace-everything confirmation,
  `.bak`), Delete backup.
- Pure parts in `SessionKit/ConfigSync/ConfigBackup.swift` (`ConfigBackupPlanner`,
  `ConfigBackupStore` over `SecretStorage`), tested with `InMemorySecretStorage`.

### Host sync (off by default)
- Settings › Config sync: a host profile, a remote path (default
  `~/.config/moshammer/config.toml`), "Push current config to the host", "Check now", "Copy
  agent instructions", "Copy path".
- **Transport:** the existing SSH exec helper with the profile's sign-in (Mosh profiles too:
  their SSH leg). Host keys: known hosts only (`TrustOnFirstUseVerifier` without a decision
  handler); a changed key fails as always. Passwords: saved or typed earlier in this run;
  otherwise the status says "needs sign-in". The sync never shows a prompt.
  `SSHConnection.exec` gained an optional `stdin` (bytes, then EOF), so the file content is
  never part of a command line.
- **Commands** (`ConfigSyncCommands`), run as `sh -c '…'` so the login shell does not
  matter. Read: `[ -e P ] || exit 44; [ -f P ] || exit 45; head -c 262145 -- P` (one byte
  over the 256 KiB limit tells "too large" apart). Write: `umask 077; mkdir -p -- dir; cat >
  P.tmp.$$ && mv -f -- P.tmp.$$ P` (new folder 0700, file 0600, atomic rename, temp file
  removed on failure). The path is single-quoted (`~/` becomes `"$HOME"/'…'`); paths must
  start with `~/` or `/` and may not contain control characters or backslashes. Hashes are
  computed on the phone from the bytes read.
- **What "the same" means:** `ConfigDigest.semantic`, the SHA-256 of the canonical encoding
  of the decoded config. Comments, spacing and key order on the host are not a change, and a
  hand-kept file keeps its comments until the phone changes something (then the phone's
  canonical file replaces it).
- **State** (`ConfigSyncPlanner.classify`, pure) from the phone's text, the host's file and
  the last synced hash: in sync; phone changed only → push (automatic, 2 s after a save;
  a failure is kept as "pending push" and retried on the next foreground); host changed
  only → **review**: validate; invalid → issues, nothing applied; valid → change summary,
  applied only by the Apply tap; both changed → conflict with both summaries relative to
  the last synced version and three choices (use host, use phone, keep both = save the
  host's version as `config.host.toml` and open the import preview). A host file that
  exists at first contact and differs is a conflict, never overwritten. No silent merges.
- **The phone is the validator.** "Check now" fetches and validates on demand and answers
  "Valid — N changes to review", "Valid — no changes", or the issue list. "Copy issues"
  produces a message for the agent: the file, each issue as `path: message` (syntax errors
  with line and column), and what to do next. "Copy change summary" copies the review.
- **Change summary** (`Configuration.changes(to:)` in MoshammerConfig): model level, grouped
  (hosts, key bars, gesture maps, Zellij actions, themes, app settings). Sensitive lines
  (host, port, user, transport, key, startup command, Mosh server command and ports,
  clipboard and paste rules, link mode, app lock, added and removed hosts) come first and
  are never cut by the "and N more" cap. Actions read as `types "git status" + Enter`.
- **When:** at launch and on return to the foreground once the lock cover is gone, at most
  every 5 minutes, at once for "Check now" and for a pending push. Never blocks; failures
  are a status line. A dot on the Settings gear and a row on the home screen say that a
  change waits.
- **Applying** goes through `AppModel.apply`: validation, `config.toml.bak`, Keychain
  backup, live refresh of open sessions (ADR 0013, Changes).
- **Sync settings live outside config.toml** (`Application Support/config-sync.json`:
  on/off, profile id, the profile's `user@host:port` at the time it was chosen, path, last
  synced hash and text, pending push). A pulled config can therefore not enable the sync or
  change its path. If the chosen profile's address differs from the recorded one (for
  example after applying a host version that changed it), the sync pauses until the user
  confirms the new address.
- Turning the sync off leaves both files as they are.

### Agent instructions instead of a tool
- `MoshammerConfig.ConfigAgentInstructions` is one text: where the file is, the workflow
  (edit, save, user taps Check now, review or issues), rules, common mistakes, the complete
  schema reference (`ConfigSchema.reference`: every table and key with type, allowed values
  and default, generated from the model's enums and initialisers where possible), action
  forms, key names, and five worked examples. The app copies it with the configured path;
  `docs/config-agent-guide.md` is the same text for the default path, kept equal by a golden
  test. Tests check that every key the model writes is in the schema and in the copied
  text, and that the examples load.

## Trust statement
Whoever can write the file on the host can propose changes to the terminal's hosts, startup
commands and macros. That is the reason for the review step, for the sensitive markers, and
for keeping the sync's own settings out of the file. The sync transfers config.toml only:
never keys, passwords or known hosts.

## Consequences
- `SessionKit` now depends on swift-crypto's `Crypto` (SHA-256); the package already did.
- `Transport`: `SSHConnection.exec(_:stdin:options:)` and `SSHExec.run(_:stdin:…)`
  (additive, default `nil`).
- `KeychainSecretStorage` takes the accessibility class (default unchanged).
- `AppModel.ConfigState` has a fourth case, `.restorePrompt`.
- After a pushed phone change the host's file is canonical TOML: an agent's comments are
  lost then. The instructions say so.
- Deleting the app no longer removes the user's hosts from the device (they stay in the
  Keychain until "Delete backup"). Host names and user names are not secrets, but this is a
  change; it is listed in the audit.
- Nothing here has run on a device (MANUAL_TESTS "Config backup and host sync").
