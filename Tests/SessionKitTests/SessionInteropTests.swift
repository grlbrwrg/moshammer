import Foundation
import KeyStore
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// The app's wiring end to end, against the docker test server: key store →
/// `SignerAuthenticator` → `SSHTransport` with a file-backed known-hosts store
/// → pump → engine, with input going through `InputController`.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(2)))
struct SessionInteropTests {
    static let port = Int(ProcessInfo.processInfo.environment["MOSHAMMER_SSH_PORT"] ?? "") ?? 2222
    static let hostFingerprints: Set<String> = [
        "SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA",
        "SHA256:VuyYj/zLzLzYc66G6Lz/+/8ofIVYcV3IglLU+C/55q0",
    ]
    static let testKeys = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "docker/test-keys")

    struct Session {
        let engine: GhosttyTerminalEngine
        let pump: TerminalSessionPump
        let prompts: Recorder<HostKeyPrompt>

        /// The viewport as text.
        func screen() throws -> String {
            let state = try engine.makeRenderState()
            state.update(honoringRenderHold: false)
            return state.rows().map(\.text).joined(separator: "\n")
        }

        func type(_ text: String) {
            var input = InputController(encoder: engine)
            pump.perform(input.insertText(text))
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

    private func temporaryKnownHosts() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "moshammer-interop-\(UUID().uuidString)").appending(path: "known_hosts.json")
    }

    private func open(_ method: SSHAuthMethod, knownHosts: URL, size: TerminalSize) async throws -> Session {
        let engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
        let prompts = Recorder<HostKeyPrompt>()
        let verifier = TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: knownHosts)) { prompt in
            prompts.append(prompt)
            return true
        }
        let transport = SSHTransport(
            connection: SSHConnectionConfig(
                host: "127.0.0.1", port: Self.port, user: "tester", authMethods: [method],
                connectTimeout: .seconds(10), authenticationTimeout: .seconds(20)),
            terminal: SSHTerminalConfig(cols: size.cols, rows: size.rows),
            hostKeyVerifier: verifier)
        let pump = TerminalSessionPump(engine: engine, transport: transport, initialSize: size)
        pump.start()
        try await eventually(timeout: .seconds(30)) { pump.connectionState == .connected || pump.connectionState.isTerminal }
        #expect(pump.connectionState == .connected)
        return Session(engine: engine, pump: pump, prompts: prompts)
    }

    @Test func keyLoginTypeResizeAndTrustOnFirstUse() async throws {
        // The committed test key, held by a key store as the app holds its own.
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let text = try String(contentsOf: Self.testKeys.appending(path: "tester_ed25519"), encoding: .utf8)
        let key = try await store.importOpenSSHPrivateKey(text, passphrase: nil, name: "tester")
        let method = SSHAuthMethod.publicKey(SignerAuthenticator(try await store.signer(for: key.id)))

        let knownHosts = temporaryKnownHosts()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }

        let session = try await open(method, knownHosts: knownHosts, size: TerminalSize(cols: 80, rows: 24))
        #expect(session.prompts.values.count == 1)
        #expect(Self.hostFingerprints.contains(session.prompts.values.first?.key.fingerprintSHA256 ?? ""))

        session.type("echo $((6*7))-ok; stty size\n")
        try await session.waitForScreen(containing: "42-ok")
        try await session.waitForScreen(containing: "24 80")

        // A resize reaches the remote pty.
        session.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        session.type("stty size\n")
        try await session.waitForScreen(containing: "30 100")
        #expect(session.pump.counters.snapshot.bytesReceived > 0)

        // The remote shell ending is reported as a disconnect.
        session.type("exit\n")
        let pump = session.pump
        try await eventually(timeout: .seconds(15)) { pump.connectionState.isTerminal }
        #expect(pump.connectionState == .disconnected(.remoteClosed(exitStatus: 0)))

        // The host is known now: a second connection does not ask.
        let second = try await open(method, knownHosts: knownHosts, size: TerminalSize(cols: 80, rows: 24))
        #expect(second.prompts.values.isEmpty)
        await second.pump.close()
        let secondPump = second.pump
        try await eventually { secondPump.connectionState == .disconnected(.closedByUser) }
    }

    @Test func passwordLoginWithASizeSetBeforeConnect() async throws {
        let knownHosts = temporaryKnownHosts()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let session = try await open(
            .password(.fixed("tester")), knownHosts: knownHosts, size: TerminalSize(cols: 90, rows: 20))
        session.type("stty size\n")
        try await session.waitForScreen(containing: "20 90")
        await session.pump.close()
    }

    @Test func wrongPasswordFails() async throws {
        let knownHosts = temporaryKnownHosts()
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
        let transport = SSHTransport(
            connection: SSHConnectionConfig(
                host: "127.0.0.1", port: Self.port, user: "tester", authMethods: [.password(.fixed("wrong"))],
                connectTimeout: .seconds(10), authenticationTimeout: .seconds(20)),
            hostKeyVerifier: TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: knownHosts)) { _ in true })
        let pump = TerminalSessionPump(
            engine: engine, transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        pump.start()
        try await eventually(timeout: .seconds(30)) { pump.connectionState.isTerminal }
        #expect(pump.connectionState == .failed(.authenticationFailed))
    }
}
