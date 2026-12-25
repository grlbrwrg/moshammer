# Moshammer

A native iPhone SSH terminal, Mosh-compatible, tuned for driving coding agents (Claude Code
and the like) inside Zellij from a phone.

<p>
  <img src="docs/screenshots/07-setup.png" width="240" alt="The first launch: How will you use Moshammer? Coding agents in Zellij, Plain shell, or Build my own">
  <img src="docs/screenshots/01-session.png" width="240" alt="A Zellij session with a test run and a tide chart, and the key bar below">
  <img src="docs/screenshots/04-settings.png" width="240" alt="Settings: the key bar editor with a preview of the Plain shell key bar">
</p>

<!-- More shots: docs/screenshots/README.md lists them. -->



## What it does

- **SSH, and Mosh-compatible.** Sessions with a stock `mosh-server` survive network
  changes, a suspended app and an app that iOS ended; they are picked up again where they
  were. The Mosh protocol support is an independent implementation (see below), with
  predictive local echo.
- **Made for Zellij and coding agents.** A configurable key bar, gestures, scroll modes and
  a terminal menu that send what Zellij and the agent expect; several live sessions with a
  switcher; a Zellij session picker.
- **Voice input.** Dictate a prompt into the terminal, in English or German; speech is
  recognised on the phone.
- **Walking mode** (optional, off by default). With the phone in your pocket, what Claude
  Code says in your Zellij panes is read aloud and you answer by voice. It needs Zellij
  0.44 or newer and Claude Code on a Linux host. It is new and still being tried out on
  walks.
- **Keys stay on the phone.** Ed25519 keys in the Keychain or P-256 keys in the Secure Enclave, optional app
  lock with Face ID, host keys trusted on first use with a hard stop on a mismatch. A
  Keychain key leaves only when you export it, as an OpenSSH file protected by a passphrase.
- **One config file.** Everything is TOML (`config.toml`, visible in the Files app). The
  settings screens read and write the same file, and it can be synced with a file on a host.
- **Nothing phones home.** No analytics, no accounts, no network calls other than your own
  SSH and Mosh connections. See [`docs/PRIVACY.md`](docs/PRIVACY.md).

## Getting it

Moshammer is on the App Store:
[**Download on the App Store**](https://apps.apple.com/de/app/moshammer/id6845229638?l=en-GB).

It can also be built and installed from source; see [`CONTRIBUTING.md`](CONTRIBUTING.md).

## Documentation

- [`docs/getting-started.md`](docs/getting-started.md): first connection, keys, Mosh on the host, Zellij
- [`docs/config.md`](docs/config.md): the config file reference
- [`docs/PRIVACY.md`](docs/PRIVACY.md): what the app stores and sends
- [`SECURITY.md`](SECURITY.md): reporting a vulnerability; [`docs/security-audit.md`](docs/security-audit.md)
- [`CONTRIBUTING.md`](CONTRIBUTING.md): building, testing, and what contributions are welcome
- [`docs/decisions/`](docs/decisions/): why things are the way they are; [`docs/mosh.md`](docs/mosh.md): how the Mosh implementation works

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

Moshammer is not affiliated with or endorsed by the Mosh project. "Mosh" is a trademark of
its owner and is used here only to say what Moshammer is compatible with.
