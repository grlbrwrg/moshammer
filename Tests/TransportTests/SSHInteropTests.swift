import Foundation
import Testing

@testable import Transport

/// Integration tests against the local test server (docker/README.md).
///
/// Enabled with `MOSHAMMER_INTEROP=1`; the server must listen on 127.0.0.1 port
/// `MOSHAMMER_SSH_PORT` (default 2222). Never prints output of the remote commands that may
/// hold secrets (the Mosh session key).
enum Interop {
    static let enabled = ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"
    static let host = "127.0.0.1"
    static let port = Int(ProcessInfo.processInfo.environment["MOSHAMMER_SSH_PORT"] ?? "") ?? 2222
    static let moshPorts: ClosedRange<Int> = {
        let parts = (ProcessInfo.processInfo.environment["MOSHAMMER_MOSH_PORTS"] ?? "61001-61011")
            .split(separator: "-").compactMap { Int($0) }
        return parts.count == 2 && parts[0] <= parts[1] ? parts[0]...parts[1] : 61001...61011
    }()

    /// Fingerprints from docker/test-keys/README.md.
    static let hostFingerprints: Set<String> = [
        "SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA",
        "SHA256:VuyYj/zLzLzYc66G6Lz/+/8ofIVYcV3IglLU+C/55q0",
    ]

    static func config(_ methods: [SSHAuthMethod], port: Int = Interop.port) -> SSHConnectionConfig {
        SSHConnectionConfig(
            host: self.host,
            port: port,
            user: "tester",
            authMethods: methods,
            connectTimeout: .seconds(10),
            authenticationTimeout: .seconds(20)
        )
    }

    static func ed25519(calls: Counter? = nil) throws -> SSHAuthMethod {
        .publicKey(try TestKeys.authenticator(named: "tester_ed25519", calls: calls))
    }

    /// Accepts any host key on first use, without asking anyone.
    static func trustingVerifier(store: InMemoryKnownHostsStore = InMemoryKnownHostsStore()) -> TrustOnFirstUseVerifier {
        TrustOnFirstUseVerifier(store: store) { _ in true }
    }

    static func transport(
        _ terminal: SSHTerminalConfig = SSHTerminalConfig(),
        configure: (inout SSHConnectionConfig) -> Void = { _ in }
    ) throws -> SSHTransport {
        var config = self.config([try self.ed25519()])
        configure(&config)
        return SSHTransport(connection: config, terminal: terminal, hostKeyVerifier: self.trustingVerifier())
    }
}

/// Collects a transport's output and states in the background.
final class Recorder: Sendable {
    private struct State {
        var bytes = Data()
        var states: [TransportState] = []
        var outputFinished = false
        var statesFinished = false
    }

    private let state = LockedBox(State())

    init(_ transport: SSHTransport) {
        let state = self.state
        Task {
            for await chunk in transport.output { state.withLock { $0.bytes.append(chunk) } }
            state.withLock { $0.outputFinished = true }
        }
        Task {
            for await next in transport.state { state.withLock { $0.states.append(next) } }
            state.withLock { $0.statesFinished = true }
        }
    }

    var text: String { self.state.withLock { String(decoding: $0.bytes, as: UTF8.self) } }
    var byteCount: Int { self.state.withLock { $0.bytes.count } }
    var states: [TransportState] { self.state.withLock { $0.states } }
    var outputFinished: Bool { self.state.withLock { $0.outputFinished } }
    var statesFinished: Bool { self.state.withLock { $0.statesFinished } }

    /// Polls until `condition` holds. Returns whether it did within `timeout`.
    func wait(timeout: Duration = .seconds(10), _ condition: @Sendable (Recorder) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(self) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(self)
    }

    func waitForText(_ needle: String, timeout: Duration = .seconds(10)) async -> Bool {
        await self.wait(timeout: timeout) { $0.text.contains(needle) }
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        self.lock.withLock { body(&self.value) }
    }
}

@Suite(.enabled(if: Interop.enabled), .serialized, .timeLimit(.minutes(2)))
struct SSHInteropTests {
    // MARK: Authentication

    @Test func ed25519KeyAuthThroughSigningCallback() async throws {
        let calls = Counter()
        let result = try await SSHExec.run(
            "echo ok-$USER",
            config: Interop.config([try Interop.ed25519(calls: calls)]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        #expect(result.stdoutText == "ok-tester\n")
        #expect(result.exitStatus == 0)
        #expect(calls.value == 1)
    }

    @Test func ecdsaP256KeyAuthThroughSigningCallback() async throws {
        let calls = Counter()
        let method = SSHAuthMethod.publicKey(try TestKeys.authenticator(named: "tester_ecdsa_p256", calls: calls))
        let result = try await SSHExec.run(
            "echo ok-$USER",
            config: Interop.config([method]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        #expect(result.stdoutText == "ok-tester\n")
        #expect(calls.value == 1)
    }

    @Test func passwordAuth() async throws {
        let result = try await SSHExec.run(
            "echo ok-$USER",
            config: Interop.config([.password(.fixed("tester"))]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        #expect(result.stdoutText == "ok-tester\n")
    }

    @Test func wrongPasswordFailsAuthentication() async throws {
        await #expect(throws: TransportError.authenticationFailed) {
            _ = try await SSHExec.run(
                "true",
                config: Interop.config([.password(.fixed("wrong-password"))]),
                hostKeyVerifier: Interop.trustingVerifier()
            )
        }
    }

    @Test func unknownKeyFailsAuthentication() async throws {
        let calls = Counter()
        await #expect(throws: TransportError.authenticationFailed) {
            _ = try await SSHExec.run(
                "true",
                config: Interop.config([.publicKey(TestKeys.unknownEd25519Authenticator(calls: calls))]),
                hostKeyVerifier: Interop.trustingVerifier()
            )
        }
        #expect(calls.value == 1)
    }

    @Test func methodsAreTriedInOrder() async throws {
        // Rejected key, skipped password prompt, wrong password, then the right key.
        let rejected = Counter()
        let accepted = Counter()
        let methods: [SSHAuthMethod] = [
            .publicKey(TestKeys.unknownEd25519Authenticator(calls: rejected)),
            .password(SSHPasswordProvider { nil }),
            .password(.fixed("wrong-password")),
            try Interop.ed25519(calls: accepted),
        ]
        let result = try await SSHExec.run(
            "echo ok",
            config: Interop.config(methods),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        #expect(result.stdoutText == "ok\n")
        #expect(rejected.value == 1)
        #expect(accepted.value == 1)
    }

    @Test func failingSignerIsReported() async throws {
        struct Cancelled: Error {}
        let key = try TestKeys.authenticator(named: "tester_ed25519")
        let failing = SSHCallbackAuthenticator(publicKey: key.publicKey) { _ in throw Cancelled() }
        await #expect(throws: TransportError.signingFailed(detail: nil)) {
            _ = try await SSHExec.run(
                "true",
                config: Interop.config([.publicKey(failing)]),
                hostKeyVerifier: Interop.trustingVerifier()
            )
        }
    }

    // MARK: Host keys

    @Test func trustOnFirstUseThenReconnect() async throws {
        let store = InMemoryKnownHostsStore()
        let prompts = LockedBox<[HostKeyPrompt]>([])
        let verifier = TrustOnFirstUseVerifier(store: store) { prompt in
            prompts.withLock { $0.append(prompt) }
            return true
        }
        let config = Interop.config([try Interop.ed25519()])

        _ = try await SSHExec.run("true", config: config, hostKeyVerifier: verifier)
        let seen = prompts.withLock { $0 }
        #expect(seen.count == 1)
        let prompt = try #require(seen.first)
        #expect(prompt.host == Interop.host)
        #expect(prompt.port == Interop.port)
        #expect(Interop.hostFingerprints.contains(prompt.key.fingerprintSHA256))
        #expect(await store.knownKeys(host: Interop.host, port: Interop.port) == [prompt.key])

        // Known now: no second prompt.
        _ = try await SSHExec.run("true", config: config, hostKeyVerifier: verifier)
        #expect(prompts.withLock { $0.count } == 1)
    }

    @Test func unknownHostWithoutDecisionAndDeclinedHost() async throws {
        let signatures = Counter()
        let config = Interop.config([try Interop.ed25519(calls: signatures)])

        let undecided = TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore(), decideUnknownHost: nil)
        do {
            _ = try await SSHExec.run("true", config: config, hostKeyVerifier: undecided)
            Issue.record("connected to an unknown host")
        } catch TransportError.hostKeyUnknown(let key) {
            #expect(Interop.hostFingerprints.contains(key.fingerprintSHA256))
        }

        let declining = TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore()) { _ in false }
        do {
            _ = try await SSHExec.run("true", config: config, hostKeyVerifier: declining)
            Issue.record("connected to a declined host")
        } catch TransportError.hostKeyRejected(let key) {
            #expect(Interop.hostFingerprints.contains(key.fingerprintSHA256))
        }
        // No credentials were used before the host was trusted.
        #expect(signatures.value == 0)
    }

    @Test func hostKeyMismatchIsAHardFail() async throws {
        let store = InMemoryKnownHostsStore()
        let stale = SSHHostKey(keyType: "ssh-ed25519", blob: Data(repeating: 0x42, count: 51))
        await store.add(stale, host: Interop.host, port: Interop.port)
        let prompts = Counter()
        let verifier = TrustOnFirstUseVerifier(store: store) { _ in
            prompts.increment()
            return true
        }
        let signatures = Counter()
        let transport = SSHTransport(
            connection: Interop.config([try Interop.ed25519(calls: signatures), .password(.fixed("tester"))]),
            hostKeyVerifier: verifier
        )
        let recorder = Recorder(transport)

        do {
            try await transport.connect()
            Issue.record("connected despite a host key mismatch")
        } catch TransportError.hostKeyMismatch(let mismatch) {
            #expect(mismatch.host == Interop.host)
            #expect(mismatch.port == Interop.port)
            #expect(mismatch.knownFingerprints == [stale.fingerprintSHA256])
            #expect(Interop.hostFingerprints.contains(mismatch.presented.fingerprintSHA256))
        }
        #expect(prompts.value == 0)
        #expect(signatures.value == 0)
        #expect(await store.knownKeys(host: Interop.host, port: Interop.port) == [stale])
        #expect(await recorder.wait { $0.statesFinished })
        let states = recorder.states
        #expect(states.count == 2)
        #expect(states.first == .connecting)
        if case .failed(.hostKeyMismatch)? = states.last {} else { Issue.record("unexpected final state") }
        await transport.close()
    }

    // MARK: Terminal session

    @Test func ptySessionEchoResizeAndCleanClose() async throws {
        let transport = try Interop.transport(SSHTerminalConfig(cols: 80, rows: 24))
        let recorder = Recorder(transport)
        try await transport.connect()
        #expect(transport.currentState == .connected)
        #expect(await recorder.wait { $0.states == [.connecting, .authenticating, .connected] })

        // The expected text only appears in the command's output, not in the echoed input.
        try await transport.write(Data("echo moshammer-$((6*7))\n".utf8))
        #expect(await recorder.waitForText("moshammer-42"))

        try await transport.write(Data("stty size; echo term=$TERM.\n".utf8))
        #expect(await recorder.waitForText("24 80"))
        #expect(await recorder.waitForText("term=xterm-256color."))

        try await transport.resize(cols: 132, rows: 43)
        try await transport.write(Data("stty size\n".utf8))
        #expect(await recorder.waitForText("43 132"))

        // A one-shot command on the same connection, next to the terminal.
        let version = try await transport.exec("zellij --version")
        #expect(version.exitStatus == 0)
        #expect(version.stdoutText.hasPrefix("zellij "))

        await transport.close()
        #expect(await recorder.wait { $0.statesFinished && $0.outputFinished })
        #expect(recorder.states.last == .disconnected(.closedByUser))
        #expect(transport.currentState == .disconnected(.closedByUser))
        await #expect(throws: TransportError.notConnected) { try await transport.write(Data("x".utf8)) }
        await #expect(throws: TransportError.notConnected) { _ = try await transport.exec("true") }
    }

    @Test func remoteExitEndsTheSessionWithItsStatus() async throws {
        let transport = try Interop.transport()
        let recorder = Recorder(transport)
        try await transport.connect()
        try await transport.write(Data("exit 3\n".utf8))
        #expect(await recorder.wait { $0.statesFinished && $0.outputFinished })
        #expect(recorder.states.last == .disconnected(.remoteClosed(exitStatus: 3)))
    }

    @Test func startupCommandRunsAsTheSessionCommand() async throws {
        let terminal = SSHTerminalConfig(
            cols: 100,
            rows: 30,
            environment: [SSHEnvironmentVariable(name: "LC_MOSHAMMER", value: "from-client")],
            startupCommand: SSHStartupCommand(#"echo "started $TERM $LC_MOSHAMMER $(stty size) it's"; exit 5"#)
        )
        let transport = try Interop.transport(terminal)
        let recorder = Recorder(transport)
        try await transport.connect()
        #expect(await recorder.wait { $0.statesFinished && $0.outputFinished })
        #expect(recorder.text.contains("started xterm-256color from-client 30 100 it's"))
        // The session ends with the command, with its exit status.
        #expect(recorder.states.last == .disconnected(.remoteClosed(exitStatus: 5)))
    }

    @Test func startupCommandWithoutLoginShell() async throws {
        let terminal = SSHTerminalConfig(
            startupCommand: SSHStartupCommand("echo plain-$((40+2)); cat", runInLoginShell: false)
        )
        let transport = try Interop.transport(terminal)
        let recorder = Recorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForText("plain-42"))
        // `cat` keeps the session open and echoes input through the PTY.
        try await transport.write(Data("ping\n".utf8))
        #expect(await recorder.wait { $0.text.components(separatedBy: "ping").count >= 3 })
        try await transport.write(Data([0x04]))  // Ctrl-D ends cat
        #expect(await recorder.wait { $0.statesFinished })
        #expect(recorder.states.last == .disconnected(.remoteClosed(exitStatus: 0)))
    }

    @Test func slowConsumerDoesNotBufferUnboundedly() async throws {
        // 16 MiB of output while nobody reads.
        let total = 16 * 1024 * 1024
        let terminal = SSHTerminalConfig(
            startupCommand: SSHStartupCommand(
                "stty -onlcr; head -c \(total) /dev/zero | tr '\\0' x",
                runInLoginShell: false
            )
        )
        let transport = try Interop.transport(terminal)
        try await transport.connect()
        try await Task.sleep(for: .seconds(2))

        // One high watermark plus at most one SSH receive window (2 MiB) waits locally.
        var iterator = transport.output.makeAsyncIterator()
        let first = try #require(await iterator.next())
        let highWatermark = 256 * 1024
        let receiveWindow = 2 * 1024 * 1024
        let upperBound: Int = highWatermark + receiveWindow + 64 * 1024
        #expect(first.count >= highWatermark)
        #expect(first.count <= upperBound)
        #expect(transport.currentState == .connected)

        var received = first.count
        var onlyExpectedBytes = first.allSatisfy { $0 == UInt8(ascii: "x") }
        while let chunk = await iterator.next() {
            received += chunk.count
            onlyExpectedBytes = onlyExpectedBytes && chunk.allSatisfy { $0 == UInt8(ascii: "x") }
        }
        #expect(received == total)
        #expect(onlyExpectedBytes)
        #expect(transport.currentState == .disconnected(.remoteClosed(exitStatus: 0)))
    }

    // MARK: Exec helper

    /// Standard input for a one-shot command (the config sync writes its file this way):
    /// empty, small, and larger than the channel window (2 MiB), each followed by EOF.
    @Test func execSendsStandardInputThenEOF() async throws {
        let connection = try await SSHConnection.connect(
            Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        let small = try await connection.exec("cat", stdin: Data("héllo\nworld".utf8))
        #expect(small.stdout == Data("héllo\nworld".utf8))
        #expect(small.exitStatus == 0)

        let empty = try await connection.exec("wc -c", stdin: Data())
        #expect(empty.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "0")

        var big = Data(count: 3 * 1024 * 1024)
        for index in stride(from: 0, to: big.count, by: 4099) { big[index] = UInt8(truncatingIfNeeded: index) }
        let echoed = try await connection.exec(
            "cat", stdin: big, options: SSHExecOptions(maxOutputBytes: 4 * 1024 * 1024, timeout: .seconds(30)))
        #expect(echoed.stdout == big)
        #expect(!echoed.truncated)

        // Without input nothing changes: the command gets no EOF from us and still ends.
        let plain = try await connection.exec("echo ok")
        #expect(plain.stdoutText == "ok\n")
        await connection.close()
    }

    @Test func execCollectsOutputAndExitStatus() async throws {
        let connection = try await SSHConnection.connect(
            Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )

        let version = try await connection.exec("zellij --version")
        #expect(version.exitStatus == 0)
        #expect(version.stdoutText.hasPrefix("zellij "))
        #expect(version.stderr.isEmpty)

        let mixed = try await connection.exec("echo out; echo err >&2; exit 7")
        #expect(mixed.stdoutText == "out\n")
        #expect(mixed.stderrText == "err\n")
        #expect(mixed.exitStatus == 7)
        #expect(!mixed.truncated)

        let missing = try await connection.exec("definitely-not-a-command-moshammer")
        #expect(missing.exitStatus == 127)

        let sessions = try await SSHExec.run("zellij list-sessions -n; true", on: connection)
        #expect(sessions.exitStatus == 0)

        let capped = try await connection.exec(
            "head -c 300000 /dev/zero",
            options: SSHExecOptions(maxOutputBytes: 1000)
        )
        #expect(capped.stdout.count == 1000)
        #expect(capped.truncated)
        #expect(capped.exitStatus == 0)

        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: TransportError.timeout(.command)) {
            _ = try await connection.exec("sleep 5", options: SSHExecOptions(timeout: .seconds(1)))
        }
        #expect(clock.now - start < .seconds(10))

        // The connection survives all of that, including several channels at once.
        async let a = connection.exec("echo a")
        async let b = connection.exec("echo b")
        #expect(try await a.stdoutText == "a\n")
        #expect(try await b.stdoutText == "b\n")

        #expect(connection.isActive)
        await connection.close()
        #expect(!connection.isActive)
        await #expect(throws: TransportError.self) { _ = try await connection.exec("true") }
    }

    @Test func keepalivesAreAnswered() async throws {
        var config = Interop.config([try Interop.ed25519()])
        config.keepaliveInterval = .milliseconds(100)
        config.keepaliveMaxMissed = 2
        let connection = try await SSHConnection.connect(config, hostKeyVerifier: Interop.trustingVerifier())
        // More than ten intervals: unanswered keepalives would have closed the connection.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(connection.isActive)
        #expect(connection.context.keepaliveReplies >= 5)
        #expect(try await connection.exec("echo alive").stdoutText == "alive\n")
        await connection.close()
    }

    @Test func remoteAddressIsTheAddressThatAnswered() async throws {
        let direct = try await SSHConnection.connect(
            Interop.config([try Interop.ed25519()]), hostKeyVerifier: Interop.trustingVerifier())
        #expect(direct.remoteAddress == "127.0.0.1")
        await direct.close()

        // A name with several addresses: whichever one the connection was made to.
        var named = Interop.config([try Interop.ed25519()])
        named.host = "localhost"
        let connection = try await SSHConnection.connect(named, hostKeyVerifier: Interop.trustingVerifier())
        #expect(["127.0.0.1", "::1"].contains(connection.remoteAddress ?? ""))
        await connection.close()
    }

    @Test func unresponsiveServerIsDetectedByKeepalive() async throws {
        let transport = try Interop.transport { config in
            config.keepaliveInterval = .milliseconds(200)
            config.keepaliveMaxMissed = 2
        }
        let recorder = Recorder(transport)
        try await transport.connect()

        // Freeze this connection's sshd process: the TCP connection stays up, nothing answers.
        let pidText = try await transport.exec("echo $PPID").stdoutText
        let pid = try #require(Int(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        _ = try? await transport.exec("kill -STOP \(pid)", options: SSHExecOptions(timeout: .seconds(2)))

        #expect(await recorder.wait { $0.statesFinished })
        #expect(recorder.states.last == .disconnected(.keepaliveTimeout))

        // Let the frozen process notice the closed connection and exit.
        _ = try await SSHExec.run(
            "kill -CONT \(pid)",
            config: Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
    }

    @Test func livenessProbeIsAnsweredOnAHealthyConnection() async throws {
        let transport = try Interop.transport { $0.keepaliveInterval = nil }
        #expect(await transport.probeLiveness(timeout: .seconds(2)) == false, "not connected yet")
        try await transport.connect()
        #expect(await transport.probeLiveness(timeout: .seconds(5)))
        #expect(await transport.probeLiveness(timeout: .seconds(5)))
        #expect(transport.currentState == .connected)
        await transport.close()
        #expect(await transport.probeLiveness(timeout: .seconds(2)) == false)
    }

    @Test func livenessProbeTimesOutOnAFrozenServerWithoutClosing() async throws {
        // No regular keepalives: only the probe looks.
        let transport = try Interop.transport { $0.keepaliveInterval = nil }
        try await transport.connect()
        let pidText = try await transport.exec("echo $PPID").stdoutText
        let pid = try #require(Int(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        _ = try? await transport.exec("kill -STOP \(pid)", options: SSHExecOptions(timeout: .seconds(2)))

        let start = ContinuousClock.now
        #expect(await transport.probeLiveness(timeout: .milliseconds(500)) == false)
        #expect(ContinuousClock.now - start < .seconds(3))
        // The probe reports; it does not close.
        #expect(transport.currentState == .connected)

        await transport.close()
        _ = try await SSHExec.run(
            "kill -CONT \(pid)",
            config: Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
    }

    @Test func closeAbortsAHandshakeThatWaitsForTheUser() async throws {
        // The host key prompt is never answered.
        let asked = Counter()
        let verifier = TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore()) { _ in
            asked.increment()
            try? await Task.sleep(for: .seconds(60))
            return false
        }
        let transport = SSHTransport(
            connection: Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: verifier
        )
        let recorder = Recorder(transport)
        let connecting = Task { try await transport.connect() }
        #expect(await recorder.wait { _ in asked.value == 1 })

        await transport.close()
        let result = await connecting.result
        #expect(throws: TransportError.cancelled) { try result.get() }
        #expect(await recorder.wait { $0.statesFinished })
        #expect(recorder.states == [.connecting, .failed(.cancelled)])
    }

    @Test func unresolvableHostGivesATypedError() async throws {
        var config = Interop.config([.password(.fixed("tester"))])
        config.host = "moshammer-does-not-exist.invalid"
        await #expect(throws: TransportError.dnsFailure(host: config.host)) {
            _ = try await SSHExec.run("true", config: config, hostKeyVerifier: Interop.trustingVerifier())
        }
    }

    @Test func closedPortGivesATypedError() async throws {
        await #expect(throws: TransportError.connectionRefused) {
            _ = try await SSHExec.run(
                "true",
                config: Interop.config([.password(.fixed("tester"))], port: 1),
                hostKeyVerifier: Interop.trustingVerifier()
            )
        }
    }

    @Test func moshServerBootstrap() async throws {
        let connection = try await SSHConnection.connect(
            Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
        let range = Interop.moshPorts
        let result = try await connection.exec(
            "mosh-server new -s -c 256 -p \(range.lowerBound):\(range.upperBound) -l LANG=C.UTF-8"
        )
        // Never print `result`: stdout holds the session key.
        #expect(result.exitStatus == 0)
        let lines = (result.stdoutText + "\n" + result.stderrText)
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }

        let connect = lines.compactMap { $0.wholeMatch(of: /MOSH CONNECT (\d+) ([A-Za-z0-9\/+]{22})/) }.first
        #expect(connect != nil, "no MOSH CONNECT line")
        if let connect {
            let port = try #require(Int(connect.1))
            #expect(range.contains(port))
        }

        // Stop the detached server again.
        let pid = lines.compactMap { $0.firstMatch(of: /detached, pid = (\d+)/) }.first.flatMap { Int($0.1) }
        #expect(pid != nil, "no pid line")
        if let pid {
            let kill = try await connection.exec("kill \(pid)")
            #expect(kill.exitStatus == 0)
        } else {
            _ = try await connection.exec("pkill -u tester mosh-server")
        }
        await connection.close()
    }
}
