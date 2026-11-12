import Foundation
import KeyStore
import MoshammerConfig
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// M2 end to end against the docker test server: a profile read from TOML, a key imported
/// into the key store, `ProfileConnector` → `SSHTransport` → pump → engine.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(2)))
struct ProfileInteropTests {
    private func knownHostsFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "moshammer-profile-interop-\(UUID().uuidString)").appending(path: "known_hosts.json")
    }

    /// The config file text for one profile of the test server.
    private func config(id: String, keyID: String?, startupCommand: String) throws -> Configuration {
        let key = keyID.map { "ssh_key = \"\($0)\"\n" } ?? ""
        let toml = """
            [[profiles]]
            id = "\(id)"
            name = "Docker test server"
            host = "127.0.0.1"
            port = \(SessionInteropTests.port)
            user = "tester"
            \(key)startup_command = \(startupCommand)
            """
        let text = ConfigCodec.encode(Presets.defaultConfiguration) + "\n" + toml
        let ids: Set<String>? = keyID.map { [$0] }
        return try ConfigCodec.decode(text, knownKeyIDs: ids).configuration
    }

    private func importKey(_ file: String, into store: any KeyStore) async throws -> SSHKeyMetadata {
        let text = try String(contentsOf: SessionInteropTests.testKeys.appending(path: file), encoding: .utf8)
        return try await store.importOpenSSHPrivateKey(text, passphrase: nil, name: file)
    }

    private struct Opened {
        let engine: GhosttyTerminalEngine
        let pump: TerminalSessionPump

        func screen() throws -> String {
            let state = try engine.makeRenderState()
            state.update(honoringRenderHold: false)
            return state.rows().map(\.text).joined(separator: "\n")
        }

        func waitForScreen(containing text: String) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while try !screen().contains(text) {
                if ContinuousClock.now > deadline {
                    Issue.record("the screen never showed the expected text")
                    throw TimedOut()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Connects the way the app's session model does.
    private func open(
        _ profile: Profile, keyStore: any KeyStore, password: SSHPasswordProvider?, knownHosts: URL
    ) async throws -> Opened {
        let plan = ProfileConnectionPlan(profile: profile)
        var connection = try await ProfileConnector.connectionConfig(for: plan, keyStore: keyStore, password: password)
        connection.connectTimeout = .seconds(10)
        connection.authenticationTimeout = .seconds(20)
        let size = TerminalSize(cols: 80, rows: 24)
        let engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
        let transport = SSHTransport(
            connection: connection, terminal: plan.terminalConfig(cols: size.cols, rows: size.rows),
            hostKeyVerifier: TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: knownHosts)) { _ in true })
        let pump = TerminalSessionPump(engine: engine, transport: transport, initialSize: size)
        pump.start()
        try await eventually(timeout: .seconds(30)) { pump.connectionState == .connected || pump.connectionState.isTerminal }
        return Opened(engine: engine, pump: pump)
    }

    @Test func ed25519KeyProfileOpensAShellAndRunsACommand() async throws {
        let knownHosts = knownHostsFile()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let key = try await importKey("tester_ed25519", into: store)
        #expect(key.type == .ed25519)
        let profile = try #require(try config(id: "docker", keyID: key.id.rawValue, startupCommand: "\"\"").profiles.first)

        let session = try await open(profile, keyStore: store, password: nil, knownHosts: knownHosts)
        #expect(session.pump.connectionState == .connected)
        var input = InputController(encoder: session.engine)
        session.pump.perform(input.insertText("echo ed-$((6*7))-ok\n"))
        try await session.waitForScreen(containing: "ed-42-ok")
        await session.pump.close()

        // The host was stored on first use, with a date.
        let hosts = try await FileKnownHostsStore(fileURL: knownHosts).allHosts()
        #expect(hosts.map(\.id) == ["127.0.0.1:\(SessionInteropTests.port)"])
        #expect(hosts.first?.firstSeen != nil)
    }

    @Test func p256KeyProfileRunsItsStartupCommand() async throws {
        // A software ECDSA P-256 key: the same algorithm and signature path as a Secure Enclave key.
        let knownHosts = knownHostsFile()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let key = try await importKey("tester_ecdsa_p256", into: store)
        #expect(key.type == .ecdsaP256)
        let profile = try #require(
            try config(id: "docker-p256", keyID: key.id.rawValue, startupCommand: "'echo started-$((40+2)); sleep 30'")
                .profiles.first)

        let session = try await open(profile, keyStore: store, password: nil, knownHosts: knownHosts)
        #expect(session.pump.connectionState == .connected)
        try await session.waitForScreen(containing: "started-42")
        await session.pump.close()
    }

    @Test func enclaveStyleKeySignsThroughTheBackend() async throws {
        // The enclave path of the key store (handle + backend closure), with the docker P-256
        // key as the "enclave" key.
        let knownHosts = knownHostsFile()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let text = try String(
            contentsOf: SessionInteropTests.testKeys.appending(path: "tester_ecdsa_p256"), encoding: .utf8)
        let store = StorageBackedKeyStore(
            storage: InMemorySecretStorage(), secureEnclave: FixedKeyEnclave(key: try OpenSSHPrivateKey.parse(text)))
        let key = try await store.generate(type: .ecdsaP256SecureEnclave, name: "enclave")
        #expect(key.fingerprint == "SHA256:6IDtALOpomp8qhb3hKhiHVocwcWl+HNnQEQxP2rkIr0")
        let profile = try #require(try config(id: "docker-se", keyID: key.id.rawValue, startupCommand: "\"\"").profiles.first)

        let plan = ProfileConnectionPlan(profile: profile)
        var connection = try await ProfileConnector.connectionConfig(for: plan, keyStore: store, password: nil)
        connection.connectTimeout = .seconds(10)
        let result = try await SSHExec.run(
            "echo se-$((6*7))", config: connection,
            hostKeyVerifier: TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: knownHosts)) { _ in true })
        #expect(result.stdoutText == "se-42\n")
        #expect(result.exitStatus == 0)
    }

    @Test func passwordProfileAsksTheProvider() async throws {
        let knownHosts = knownHostsFile()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let profile = try #require(try config(id: "docker-pw", keyID: nil, startupCommand: "\"\"").profiles.first)
        let asked = Recorder<Bool>()
        let session = try await open(
            profile, keyStore: InMemoryKeyStore(),
            password: SSHPasswordProvider {
                asked.append(true)
                return "tester"
            }, knownHosts: knownHosts)
        #expect(session.pump.connectionState == .connected)
        #expect(asked.values.count == 1)
        await session.pump.close()
    }

    @Test func refusedKeyFallsBackToThePassword() async throws {
        let knownHosts = knownHostsFile()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let store = InMemoryKeyStore()
        let stranger = try await store.generate(type: .ed25519, name: "not authorized")
        let profile = try #require(
            try config(id: "docker-fb", keyID: stranger.id.rawValue, startupCommand: "\"\"").profiles.first)

        let asked = Recorder<Bool>()
        let session = try await open(
            profile, keyStore: store,
            password: SSHPasswordProvider {
                asked.append(true)
                return "tester"
            }, knownHosts: knownHosts)
        #expect(session.pump.connectionState == .connected)
        #expect(asked.values.count == 1, "the password is asked for only after the key was refused")
        await session.pump.close()

        // Cancelling the prompt ends in an authentication failure.
        let cancelled = try await open(
            profile, keyStore: store, password: SSHPasswordProvider { nil }, knownHosts: knownHosts)
        #expect(cancelled.pump.connectionState == .failed(.authenticationFailed))

        // An accepted key never asks.
        let good = try await importKey("tester_ed25519", into: store)
        let goodProfile = try #require(
            try config(id: "docker-ok", keyID: good.id.rawValue, startupCommand: "\"\"").profiles.first)
        let notAsked = Recorder<Bool>()
        let third = try await open(
            goodProfile, keyStore: store,
            password: SSHPasswordProvider {
                notAsked.append(true)
                return nil
            }, knownHosts: knownHosts)
        #expect(third.pump.connectionState == .connected)
        #expect(notAsked.values.isEmpty)
        await third.pump.close()
    }
}

/// A Secure Enclave stand-in that always "generates" the given software key.
private struct FixedKeyEnclave: SecureEnclaveP256Backend {
    let key: SSHPrivateKey

    func generateKey() async throws -> SecureEnclaveKeyHandle {
        SecureEnclaveKeyHandle(handle: key.rawPrivateKey, publicKeyX963: Data(key.publicKey.blob.suffix(65)))
    }

    func sign(_ data: Data, handle: SecretBytes) async throws -> ECDSASignatureBytes {
        try await SoftwareEnclave().sign(data, handle: handle)
    }
}
