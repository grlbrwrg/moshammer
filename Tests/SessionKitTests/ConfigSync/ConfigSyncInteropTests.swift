import Foundation
import KeyStore
import MoshammerConfig
import Testing
import Transport

@testable import SessionKit

/// The config sync against the docker test server (ADR 0017): the real commands over real
/// exec channels. Everything lives under one directory in the test user's home, removed at
/// the end of each test.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(2)))
struct ConfigSyncInteropTests {
    private struct Host {
        let config: SSHConnectionConfig
        let verifier: any HostKeyVerifier
        let directory: String

        func remote(_ path: String) -> SSHConfigSyncRemote {
            SSHConfigSyncRemote(config: config, hostKeyVerifier: verifier, path: path)
        }

        /// Runs a shell command on the host (test set-up and inspection).
        func sh(_ script: String) async throws -> SSHExecResult {
            try await SSHExec.run("sh -c " + SSHShellQuoting.singleQuoted(script), config: config, hostKeyVerifier: verifier)
        }

        func cleanUp() async {
            _ = try? await sh("rm -rf -- \"$HOME\"/\(SSHShellQuoting.singleQuoted(directory))")
        }
    }

    private func host() async throws -> Host {
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let text = try String(contentsOf: SessionInteropTests.testKeys.appending(path: "tester_ed25519"), encoding: .utf8)
        let key = try await store.importOpenSSHPrivateKey(text, passphrase: nil, name: "tester")
        let method = SSHAuthMethod.publicKey(SignerAuthenticator(try await store.signer(for: key.id)))
        let config = SSHConnectionConfig(host: "127.0.0.1", port: SessionInteropTests.port, user: "tester", authMethods: [method])
        // The test server's key, trusted as the app would after a first session.
        let verifier = TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore()) { prompt in
            SessionInteropTests.hostFingerprints.contains(prompt.key.fingerprintSHA256)
        }
        return Host(config: config, verifier: verifier, directory: "moshammer-sync-test-\(UUID().uuidString)")
    }

    private let text = ConfigCodec.encode(Presets.defaultConfiguration)

    @Test func pushCreatesDirectoryAndFileWithPrivateModesAndPullReturnsTheSameBytes() async throws {
        let host = try await host()
        let path = "~/\(host.directory)/nested/config.toml"
        let remote = host.remote(path)
        do {
            #expect(try await remote.read() == .missing)

            // Bytes that would show any mangling: UTF-8, CRLF, a NUL-free binary-ish tail, no final newline.
            let data = Data((text + "# ümlaut ✓ 'quotes' \"double\" $HOME `x` \\n\r\nlast").utf8)
            try await remote.write(data)
            #expect(try await remote.read() == .content(data))

            let modes = try await host.sh(
                "cd \"$HOME\"/\(host.directory) && stat -c '%a %n' . nested nested/config.toml && ls -A nested")
            #expect(modes.stdoutText == "700 .\n700 nested\n600 nested/config.toml\nconfig.toml\n")   // and no temp file left
        } catch {
            await host.cleanUp()
            throw error
        }
        await host.cleanUp()
    }

    @Test func overwriteIsAtomicAndKeepsPrivateModeAndLeavesNoTempFile() async throws {
        let host = try await host()
        let path = "~/\(host.directory)/config.toml"
        let remote = host.remote(path)
        do {
            try await remote.write(Data("first\n".utf8))
            // The file is replaced by a rename: a new inode, never a truncated file.
            let before = try await host.sh("stat -c %i \"$HOME\"/\(host.directory)/config.toml").stdoutText
            _ = try await host.sh("chmod 644 \"$HOME\"/\(host.directory)/config.toml")
            try await remote.write(Data("second\n".utf8))
            let after = try await host.sh(
                "cd \"$HOME\"/\(host.directory) && stat -c '%i %a' config.toml && ls -A && cat config.toml")
            let lines = after.stdoutText.split(separator: "\n").map(String.init)
            #expect(lines.count == 3)
            #expect(lines[0].hasSuffix(" 600"))
            #expect(lines[0].split(separator: " ").first.map(String.init) != before.trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(lines[1] == "config.toml")
            #expect(lines[2] == "second")
        } catch {
            await host.cleanUp()
            throw error
        }
        await host.cleanUp()
    }

    @Test func remoteEditIsDetectedAndReviewedAndInvalidEditIsReported() async throws {
        let host = try await host()
        let path = "~/\(host.directory)/config.toml"
        let remote = host.remote(path)
        do {
            var settings = ConfigSyncSettings(enabled: true, profileID: "docker", endpoint: "tester@127.0.0.1:2222", remotePath: path)
            #expect(await ConfigSync.check(localText: text, settings: settings, remote: remote).outcome == .needsFirstPush)
            let pushed = await ConfigSync.push(localText: text, settings: settings, remote: remote)
            #expect(pushed.outcome == .pushed)
            settings = pushed.settings
            #expect(await ConfigSync.check(localText: text, settings: settings, remote: remote).outcome == .inSync)

            // An agent on the host appends a host (a valid edit, with a comment).
            let file = "\"$HOME\"/\(host.directory)/config.toml"
            _ = try await host.sh(
                "printf '%s\\n' '# added by an agent' '[[profiles]]' 'id = \"pi\"' 'host = \"10.0.0.5\"' 'user = \"pi\"' >> \(file)")
            let edited = await ConfigSync.check(localText: text, settings: settings, remote: remote)
            guard case .review(let review) = edited.outcome else {
                Issue.record("expected a review, got \(edited.outcome.checkResultText)")
                await host.cleanUp()
                return
            }
            #expect(review.changes.rendered().contains("! added pi: pi@10.0.0.5:22 over ssh, password sign-in"))
            #expect(review.remoteText.contains("# added by an agent"))

            // Then breaks it.
            _ = try await host.sh("printf '%s\\n' 'port = 70000' >> \(file)")
            let broken = await ConfigSync.check(localText: text, settings: settings, remote: remote)
            guard case .remoteInvalid(let invalid) = broken.outcome else {
                Issue.record("expected invalid, got \(broken.outcome.checkResultText)")
                await host.cleanUp()
                return
            }
            #expect(invalid.copyText(remotePath: path).contains("profiles[0].port: 70000 is not a valid port"))
            // Nothing was written by either check.
            #expect(try await host.sh("tail -n 1 \(file)").stdoutText == "port = 70000\n")
        } catch {
            await host.cleanUp()
            throw error
        }
        await host.cleanUp()
    }

    @Test func oversizedRemoteFileIsRefusedUnread() async throws {
        let host = try await host()
        let path = "~/\(host.directory)/config.toml"
        let remote = host.remote(path)
        do {
            let limit = ConfigSyncCommands.maxBytes
            _ = try await host.sh(
                "mkdir -p \"$HOME\"/\(host.directory) && head -c \(limit + 1) /dev/zero | tr '\\0' 'a' > \"$HOME\"/\(host.directory)/config.toml")
            #expect(try await remote.read() == .tooLarge)
            let check = await ConfigSync.check(localText: text, settings: ConfigSyncSettings(enabled: true, remotePath: path), remote: remote)
            guard case .remoteInvalid(let invalid) = check.outcome else {
                Issue.record("expected invalid")
                await host.cleanUp()
                return
            }
            #expect(invalid.summary.contains("larger than 256 KiB"))

            // Exactly the limit is read in full.
            _ = try await host.sh("head -c \(limit) /dev/zero | tr '\\0' 'a' > \"$HOME\"/\(host.directory)/config.toml")
            guard case .content(let data) = try await remote.read() else {
                Issue.record("expected content")
                await host.cleanUp()
                return
            }
            #expect(data.count == limit)
        } catch {
            await host.cleanUp()
            throw error
        }
        await host.cleanUp()
    }

    @Test func pathsWithSpacesQuotesAndShellSyntax() async throws {
        let host = try await host()
        let path = "~/\(host.directory)/my cfg's dir $(touch pwned) `id`/con fig;x.toml"
        let remote = host.remote(path)
        do {
            try await remote.write(Data(text.utf8))
            #expect(try await remote.read() == .content(Data(text.utf8)))
            let listing = try await host.sh("cd \"$HOME\"/\(host.directory) && ls -A && ls -A */ && ls -A \"$HOME\" | grep -c pwned")
            #expect(listing.stdoutText == "my cfg's dir $(touch pwned) `id`\ncon fig;x.toml\n0\n")

            // A directory at the path is neither read nor replaced.
            let folder = host.remote("~/\(host.directory)/my cfg's dir $(touch pwned) `id`")
            await #expect(throws: ConfigSyncFailure.notAFile) { _ = try await folder.read() }
            await #expect(throws: ConfigSyncFailure.notAFile) { try await folder.write(Data("x".utf8)) }
            await #expect(throws: ConfigSyncFailure.invalidPath(.controlCharacter)) {
                _ = try await host.remote("~/a\nb").read()
            }
        } catch {
            await host.cleanUp()
            throw error
        }
        await host.cleanUp()
    }

    @Test func unknownHostKeyAndMissingPasswordAreStatusesNotPrompts() async throws {
        let host = try await host()
        let strict = SSHConfigSyncRemote(
            config: host.config, hostKeyVerifier: TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore(), decideUnknownHost: nil),
            path: "~/\(host.directory)/config.toml")
        await #expect(throws: ConfigSyncFailure.hostKeyUnconfirmed) { _ = try await strict.read() }

        // A password profile without a saved password: the provider has nothing and says so.
        let flag = ConfigSyncPasswordFlag()
        var config = host.config
        config.authMethods = [.password(SSHPasswordProvider { flag.setMissing(); return nil })]
        let passwordless = SSHConfigSyncRemote(
            config: config, hostKeyVerifier: host.verifier, path: "~/\(host.directory)/config.toml", passwordFlag: flag)
        await #expect(throws: ConfigSyncFailure.needsSignIn) { _ = try await passwordless.read() }

        // Nothing listens there: a quiet failure.
        var dead = host.config
        dead.port = 1
        let unreachable = SSHConfigSyncRemote(config: dead, hostKeyVerifier: host.verifier, path: "~/x.toml")
        do {
            _ = try await unreachable.read()
            Issue.record("expected a failure")
        } catch {
            guard case .unreachable = error else {
                Issue.record("expected unreachable, got \(error)")
                return
            }
        }
        await host.cleanUp()
    }
}
