# 0005 — SSH library

Date: 2026-11-10

## Context
`Transport` needs an SSH client that builds on Linux and iOS and offers: a PTY session with
window-change, exec channels (`zellij list-sessions -n`, `mosh-server new`), Ed25519 and ECDSA P-256
user auth through a **signing callback** (a Secure Enclave key cannot be handed over, and `Transport`
may not import Security or the KeyStore target), password auth, a host key callback with the raw key
(trust on first use, hard fail on mismatch), keepalive, and algorithms that OpenSSH 10 accepts by
default. Licenses: MIT, Apache-2.0 or BSD only. Versions checked on 2026-11-10; the sources of the
first three options were read, and the chosen one is verified by interop tests against OpenSSH 10.0.

## Options considered
| Option | License | Signing callback | Rest of the criteria | Weight and risk |
|---|---|---|---|---|
| **apple/swift-nio-ssh 0.15.1** (2026-10-26), unmodified | Apache-2.0 | **No.** `NIOSSHPrivateKey` only wraps concrete swift-crypto keys. `init(secureEnclaveP256Key:)` exists, but only under `#if canImport(Darwin)`: not testable on Linux, and it would pull the CryptoKit Secure Enclave type into `Transport`. Upstream PR #220 (`NIOSSHExternalSigner`) is open and unreviewed since 2026-09. | PTY, window-change, exec, env, exit-status, password, host key delegate with async promise: yes. No public keepalive (global requests are internal). curve25519-sha256, ecdh-nistp256/384/521, aes128/256-gcm@openssh.com; host keys ed25519 and ecdsa. No chacha20-poly1305, no post-quantum KEX. | swift-nio, swift-crypto (already used), swift-atomics, plus swift-collections and swift-system through swift-nio. All Apple, all Apache-2.0. Swift 6 mode, Sendable-annotated. |
| orlandos-nl/Citadel 0.12.1 (2026-04) | MIT | Sync only, via the custom key protocols of its NIOSSH fork | PTY and exec helpers, SFTP, RSA, OpenSSH key parsing, AES-CTR: more than we need | Depends on a **personal fork** (`Wellz26/swift-nio-ssh` 0.3.x, 0 stars, forked from `Joannis/swift-nio-ssh`, last upstream sync before the Sendable work), plus BigInt, swift-log and a C bcrypt target. Swift 5.9 tools, iOS 17+. |
| The Citadel fork of swift-nio-ssh directly | Apache-2.0 | Sync only (`NIOSSHPrivateKeyProtocol`) | As upstream, minus recent fixes; `NIOSSHPrivateKey` is not Sendable | A security-critical dependency on a single person's fork that trails upstream |
| libssh2 through a C wrapper | BSD-3 | Yes (sign callback) | Blocking C API, needs OpenSSL or mbedTLS cross-built for iOS under xtool | Heavy; a second crypto stack |
| **apple/swift-nio-ssh 0.15.1, vendored, with a small additive patch** | Apache-2.0 | Yes: `NIOSSHExternalSigner`, same shape as PR #220 | As the first row, plus `sendKeepAliveRequest` | As the first row. We carry a 139-line patch (`Vendor/swift-nio-ssh/moshammer.patch`). |

A GitHub search found nothing else that fits: the other Swift SSH libraries wrap libssh2
(Shout, SwiftSH, NSRemoteShell) or swift-nio-ssh (swift-ssh-client, inactive since 2023), and
GitSwiftHQ/Traversio is for Apple platforms only and has a non-standard license.

## Decision
Use **apple/swift-nio-ssh 0.15.1 directly** (no Citadel), **vendored in `Vendor/swift-nio-ssh`** as a
local path package with two additive changes, documented in `Vendor/swift-nio-ssh/MOSHAMMER_PATCH.md`:

1. `NIOSSHExternalSigner` and `NIOSSHPrivateKey(externalSigner:)`: user auth signs through a callback.
2. `NIOSSHHandler.sendKeepAliveRequest(promise:)`: a `keepalive@openssh.com` global request.

```swift
.package(path: "Vendor/swift-nio-ssh"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.100.0"),
.package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
```

Why vendored and not a remote fork: unmodified upstream fails the one hard requirement, and the
alternatives are a third party's fork or an unmerged PR branch that can be rebased away. A vendored
copy is pinned, reviewable in our own history, and needs no extra GitHub repository. It is 70 files
and about 780 KB. When upstream releases an external signer, we switch to
`.package(url: "https://github.com/apple/swift-nio-ssh.git", …)`; only the adapter `SignerBridge` in
`Sources/Transport/SSHConnection.swift` and the keepalive call touch the patched API.

`Transport` exposes its own types only (`SSHAuthenticator`, `HostKeyVerifier`, `TerminalTransport`);
no NIO type is public, so the library stays replaceable.

**Signing is asynchronous for us, synchronous in the library.** `SSHAuthenticator.sign` is `async`
(Face ID). NIOSSH signs synchronously on the event loop, so `SignerBridge` blocks that event loop
thread until the authenticator answers, limited by `authenticationTimeout`. Only handshakes wait there;
other connections on the same thread stall for the length of the prompt. NIOSSH does not ask the
server first whether a key is acceptable, so every offered key costs one signature: profiles should
name one key, not try all.

**Networking.** On Apple platforms `Transport` uses swift-nio-transport-services
(`NIOTSConnectionBootstrap`, Network.framework); on Linux `ClientBootstrap` (POSIX sockets). The choice
is one `#if canImport(NIOTransportServices) && canImport(Network)` in `SSHConnection.bootstrap`; all
other code is shared, so the Linux tests cover everything except that bootstrap and its error mapping.
Network.framework is the supported stack on iOS (VPN and cellular policies, IPv6-only/NAT64 networks,
path updates). A TCP connection does not survive a Wi-Fi ↔ cellular change with either stack. What
matters is noticing the loss quickly and reconnecting (M5): Network.framework fails the connection
when its path goes away, and the SSH keepalive (default 30 s, 3 missed) catches silent losses.
Re-attaching Zellij through the startup command restores the session; Mosh covers real roaming.

## Consequences
- New packages: swift-nio 2.105.0, swift-nio-transport-services 1.28.0 (linked on iOS and macOS only),
  swift-atomics 1.3.1, swift-collections 1.7.5, swift-system 1.8.1. All Apache-2.0. No swift-log, no
  BigInt, no C code.
- We own a patch. Each upstream update means re-applying it (steps in `MOSHAMMER_PATCH.md`) and
  running the interop tests. Upstream's own unit tests are not vendored.
- Ciphers are AES-GCM only. OpenSSH 10 defaults accept that (verified against 10.0). A server
  restricted to chacha20-poly1305 or to post-quantum KEX only cannot be reached; the error is
  `protocolError("no common algorithms")`. RSA host keys and RSA user keys are not supported (RSA user
  keys are a non-goal).
- The host key algorithm preference is fixed in NIOSSH, so a host presents the same key type every
  time. `KnownHostsCheck` therefore treats a new key type for a known host as a mismatch.
- Startup commands run as an `exec` request on the PTY channel (like `ssh -t host cmd`), by default
  wrapped as `exec $SHELL -lc '…'` so that `~/.profile` paths apply. `LANG` and other variables go
  through SSH `env` requests and depend on the server's `AcceptEnv`; nothing is sent by default.
- Output backpressure: the session channel reads manually. `OutputBuffer` stops reading at 256 KiB;
  NIOSSH then stops extending the 2 MiB receive window, and the server stops sending.
- **Unverified:** the iOS build. The `NIOTransportServices` branch (about 10 lines plus `NWError`
  mapping) has never been compiled, because there is no Darwin SDK on the dev box. swift-nio,
  swift-nio-ssh and swift-nio-transport-services declare iOS support and are widely used there; the
  risk is in our untested lines and in xtool resolving a local path package. Check both with the first
  `xtool dev` build after this change.

## Status
Vendoring with the patch approved by the maintainer on 2026-11-10.
