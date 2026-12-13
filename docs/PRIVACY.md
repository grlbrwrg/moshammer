# Privacy

Moshammer collects no data. There are no accounts, no analytics, no crash reporting and no
advertising, and the app makes no network connections other than the SSH and Mosh
connections you set up yourself.

## What stays on your iPhone

- **Keys and passwords.** SSH private keys, passwords you chose to save, and the keys of
  running Mosh sessions are stored in the iOS Keychain on the device.
- **Configuration.** Hosts, key bars, gestures, themes and other settings are in
  `config.toml` in the app's Documents folder, which you can see in the Files app. A copy
  is kept in the Keychain so that it survives deleting the app.
- **Known hosts.** The host keys of servers you connected to.

Terminal content is shown and then gone: it is not written to disk or to any log.

## What leaves your iPhone, and where it goes

- **Your terminal sessions** go to the hosts you connect to, encrypted by SSH or Mosh.
- **Config sync** (off unless you turn it on) copies `config.toml` to and from a file on a
  host you choose, over SSH.
- **A private key you export** (Settings › Keys, a key, Export private key…) goes where you
  send it with the share sheet, as a file encrypted with a passphrase you choose. Nothing
  leaves without that step; Secure Enclave keys cannot be exported at all.
- **The clipboard.** A remote program can ask to put text on the clipboard; you are asked,
  per host. Remote programs can never read your clipboard.
- **Walking mode** (off unless you turn it on) reads what Claude Code says on your hosts
  aloud with the system voice and types your spoken replies into its panes. For that it
  follows Claude Code's own conversation files on the host during the walk. The
  microphone is open for the whole walk, because iOS does not let a locked iPhone start
  recording; its sound is only passed to speech recognition while the app listens (after
  a read-out, and during one to hear you say "stop", unless that is switched off) and is
  dropped otherwise. Speech is recognised on the iPhone, and what is
  read and what you reply are neither stored nor written to any log. For troubleshooting,
  the app keeps a list of what happened on the current walk, including what it heard you
  say, in memory only; it is dropped when the next walk starts or the app closes, and
  leaves the app only if you tap "Copy log". They travel over your own SSH connection to
  the host and nowhere else.

Nothing is sent to the developer or to any third party.

## Permissions

- **Local network:** to reach servers on your own network.
- **Microphone and speech recognition:** for voice input and walking mode. Speech is
  recognised on the iPhone; audio is not stored and not sent anywhere.
- **Background audio:** only during a walk in walking mode, so that the app can speak and
  listen while the iPhone is locked.
- **Face ID:** for the optional app lock.

## Deleting your data

Everything is on your iPhone, so you delete it there:

- Hosts and settings: delete them in the app, or delete `config.toml` in the Files app.
- Keys: Settings › Keys, then delete each key. Saved passwords go with their host.
- The copy of the settings in the Keychain: Settings › Import and export › Delete backup.

Deleting the app removes `config.toml`, but iOS keeps an app's Keychain items after the
app is deleted: delete the keys and the backup in the app first if you want them gone too.
Data on your hosts (your sessions, a synced config file) is yours to delete there.

## Contact

Questions about privacy: open an issue in the project's repository,
https://github.com/grlbrwrg/moshammer/issues.

Last updated: 2026-12-13.
