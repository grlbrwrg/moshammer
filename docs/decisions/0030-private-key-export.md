# 0030: Private keys can be exported, only encrypted with a passphrase

## Context

A key made or imported on the iPhone could not leave it: the key screen said "cannot be
exported from the app in this version". That loses the key with the phone, and a new phone
or a second device has to be added to every server again. `KeyStore` could already write an
unencrypted OpenSSH file (for tests); the import already read encrypted ones.

Considered:

- **Unencrypted export.** What `ssh-keygen -N ""` writes. The file lands in iCloud Drive,
  in a mail or on another device in plain text, where nothing protects it.
- **iCloud Keychain sync** (`kSecAttrSynchronizable`). No file at all, but every key would
  leave the phone without a visible step, its safety would rest on the Apple ID and every
  device signed in to it, and the single key index would be overwritten between devices.
  Left for iPad support (#29), as a per-key opt-in if at all.
- **An encrypted OpenSSH file through the share sheet.** The format every OpenSSH tool and
  Moshammer's import read.

## Decision

- Key detail › **Export private key…**, for Keychain keys (Ed25519, imported P-256).
  Secure Enclave keys stay non-exportable; their screen suggests a key per device instead.
- **Face ID or the passcode first**, also with the app lock off: it is the most sensitive
  thing the app does. A device without a passcode has nothing to ask, as for the app lock.
- **A passphrase is required**, typed twice, at least 8 characters
  (`KeyExportPassphrase`). There is no unencrypted export in the app; `KeyStore`'s export
  takes a passphrase and refuses an empty one.
- **The file is what `ssh-keygen -Z aes256-ctr -a 64` writes**: `openssh-key-v1`,
  aes256-ctr, bcrypt with a random 16-byte salt and 64 rounds (ssh-keygen's default is 16;
  64 take about half a second on the phone and make guessing four times slower). Named
  `id_ed25519_<name>` or `id_ecdsa_<name>`. Tests: with ssh-keygen's salt, rounds and check
  integer the export of a fixture is byte for byte ssh-keygen's file; ssh-keygen opens a
  fresh export with the passphrase (where it is installed, as on CI); Moshammer's import
  takes it back.
- **The share sheet** sends it (Save to Files, AirDrop, …). The file is written to
  `tmp/export` with complete file protection and removed when the sheet closes and at
  launch, like a config export. It is never shown and never put on the clipboard.

## Consequences

- "Keys stay on the phone" now has an exception the user makes, one key at a time, with a
  passphrase; README, `docs/PRIVACY.md` and the security audit (section 13) say so.
- The file's safety is the passphrase's: bcrypt slows guessing, it does not stop it for a
  weak passphrase. The screen says to use a long one.
- The passphrase is held in Swift strings while the sheet is open; they cannot be wiped,
  like the import's passphrase and the login password.
