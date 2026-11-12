# Vendored swift-nio-ssh (patched)

This directory is a copy of [apple/swift-nio-ssh](https://github.com/apple/swift-nio-ssh)
**0.15.1** (commit `d1985926494b624e751b379009dc83f3395fd88a`, Apache-2.0, see `LICENSE.txt`),
reduced to the `NIOSSH` library target. Why it is vendored: `docs/decisions/0005-ssh-library.md`.

Left out: `Sources/NIOSSHClient`, `Sources/NIOSSHServer`, `Sources/NIOSSHPerformanceTester`,
`Sources/NIOSSH/Docs.docc`, `Tests`, `Benchmarks`, CI files. `Package.swift` is reduced accordingly.

## Changes against upstream (Apache-2.0 §4b notice)

All changes are additive and marked `MOSHAMMER PATCH` in the source. `moshammer.patch` is the
full diff of `Sources/` against upstream 0.15.1.

1. `Sources/NIOSSH/Keys And Signatures/NIOSSHPrivateKey.swift`: external signer.
   New `public protocol NIOSSHExternalSigner` and `NIOSSHPrivateKey.init(externalSigner:)`, so
   that user authentication can sign with a key NIOSSH never holds (Secure Enclave, Keychain).
   Same API shape as upstream PR [#220](https://github.com/apple/swift-nio-ssh/pull/220)
   (open as of 2026-11-10), written independently.
2. `Sources/NIOSSH/MoshammerKeepAlive.swift` (new file): `NIOSSHHandler.sendKeepAliveRequest(promise:)`,
   a `keepalive@openssh.com` global request built on the existing internal
   `sendGlobalRequestMessage`.

## Updating

1. Replace `Sources/NIOSSH` with the new upstream release (without `Docs.docc`).
2. From the repository root: `git apply -p1 --directory=Vendor/swift-nio-ssh Vendor/swift-nio-ssh/moshammer.patch`
   (or redo the two changes by hand; they are small).
3. Update the version and commit above, regenerate `moshammer.patch`, and run
   `MOSHAMMER_INTEROP=1 swift test --filter TransportTests` against the docker test server.

Drop change 1 and depend on upstream directly once PR #220 (or an equivalent) is released; change 2
can then be replaced by `sendTCPForwardingRequest(.cancel(host: "", port: 0))` as a liveness probe,
or kept as a tiny fork.
