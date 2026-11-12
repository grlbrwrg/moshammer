import Crypto
import Foundation
import NIOCore
import NIOPosix
import Transport

@testable import MoshKit

/// Access to the local test server (docker/README.md) for the Mosh interop tests.
///
/// Enabled with `MOSHAMMER_INTEROP=1`. Never prints output of remote commands that may hold
/// the Mosh session key.
enum MoshInterop {
    static let environment = ProcessInfo.processInfo.environment
    static let enabled = environment["MOSHAMMER_INTEROP"] == "1"
    static let host = "127.0.0.1"
    static let sshPort = Int(environment["MOSHAMMER_SSH_PORT"] ?? "") ?? 2222
    static let moshPorts: ClosedRange<Int> = {
        let parts = (environment["MOSHAMMER_MOSH_PORTS"] ?? "61001-61011").split(separator: "-").compactMap { Int($0) }
        return parts.count == 2 && parts[0] <= parts[1] ? parts[0]...parts[1] : 61001...61011
    }()

    static let keyDirectory = URL(filePath: #filePath)
        .deletingLastPathComponent()  // MoshKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appending(path: "docker/test-keys")

    struct SetupError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// The committed Ed25519 test key (unencrypted `openssh-key-v1`), as an authenticator.
    static func authenticator() throws -> SSHCallbackAuthenticator {
        let publicLine = try String(contentsOf: keyDirectory.appending(path: "tester_ed25519.pub"), encoding: .utf8)
        guard let publicKey = SSHUserPublicKey(openSSH: publicLine) else { throw SetupError("bad public key file") }
        let pem = try String(contentsOf: keyDirectory.appending(path: "tester_ed25519"), encoding: .utf8)
        let base64 = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let file = Data(base64Encoded: base64) else { throw SetupError("bad private key file") }
        // The private section ends with: string "ssh-ed25519", string public (32), string seed+public (64), comment.
        // Find the 64-byte string that ends with the public key.
        let publicBytes = Array(publicKey.blob.suffix(32))
        let bytes = Array(file)
        var seed: [UInt8]?
        if bytes.count >= 68 {
            for index in 0...(bytes.count - 68) where Array(bytes[index..<index + 4]) == [0, 0, 0, 64] {
                let candidate = Array(bytes[index + 4..<index + 68])
                if Array(candidate.suffix(32)) == publicBytes { seed = Array(candidate.prefix(32)) }
            }
        }
        guard let seed else { throw SetupError("no Ed25519 key found in the test key file") }
        let seedData = Data(seed)
        return SSHCallbackAuthenticator(publicKey: publicKey) { challenge in
            try Curve25519.Signing.PrivateKey(rawRepresentation: seedData).signature(for: challenge)
        }
    }

    static func sshConfig() throws -> SSHConnectionConfig {
        SSHConnectionConfig(
            host: host,
            port: sshPort,
            user: "tester",
            authMethods: [.publicKey(try authenticator())],
            connectTimeout: .seconds(10),
            authenticationTimeout: .seconds(20)
        )
    }

    static func verifier() -> TrustOnFirstUseVerifier {
        TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore()) { _ in true }
    }

    static func serverConfig(startup: MoshStartupCommand? = nil) -> MoshServerConfig {
        MoshServerConfig(portRange: moshPorts, startupCommand: startup)
    }

    static func transport(
        cols: Int = 80,
        rows: Int = 24,
        startup: MoshStartupCommand? = nil,
        options: MoshOptions = MoshOptions()
    ) throws -> MoshTransport {
        MoshTransport(
            ssh: try sshConfig(), server: serverConfig(startup: startup), cols: cols, rows: rows, options: options,
            hostKeyVerifier: verifier())
    }

    /// Runs a command as `tester` over SSH. The output must not be printed by callers when it
    /// can contain a session key.
    @discardableResult
    static func remote(_ command: String) async throws -> SSHExecResult {
        try await SSHExec.run(command, config: try sshConfig(), hostKeyVerifier: verifier())
    }

    /// Starts `mosh-server` without a client and returns where it listens.
    static func startServer() async throws -> (endpoint: MoshEndpoint, pid: Int?) {
        let result = try await remote(MoshBootstrap.command(serverConfig(), locale: "C.UTF-8"))
        let reply = try MoshBootstrap.parse(stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitStatus)
        var pid: Int?
        if let range = result.stderrText.range(of: "pid = ") {
            pid = Int(result.stderrText[range.upperBound...].prefix { $0.isNumber })
        }
        return (MoshEndpoint(host: host, port: reply.port, key: reply.key), pid)
    }

    static func serverCount() async throws -> Int {
        let result = try await remote("pgrep -c -x mosh-server; true")
        return Int(result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    static func killAllServers(signal: String = "TERM") async {
        _ = try? await remote("pkill -\(signal) -x mosh-server; true")
    }

    /// Waits until the number of `mosh-server` processes satisfies `condition`.
    static func waitForServerCount(timeout: Duration = .seconds(8), _ condition: (Int) -> Bool) async throws -> Int {
        let deadline = ContinuousClock.now + timeout
        var count = try await serverCount()
        while !condition(count), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
            count = try await serverCount()
        }
        return count
    }

    // MARK: Container control (root inside the container, for tc netem)

    /// `podman exec <container>` or `docker exec <container>`; `nil` when neither is usable
    /// (for example inside the CI test container). Override with `MOSHAMMER_CONTAINER_EXEC`.
    static let containerExec: [String]? = {
        if let override = environment["MOSHAMMER_CONTAINER_EXEC"] {
            let words = override.split(separator: " ").map(String.init)
            return words.isEmpty ? nil : words
        }
        let container = environment["MOSHAMMER_CONTAINER"] ?? "moshammer-testserver"
        for tool in ["podman", "docker"] {
            for directory in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
                let path = "\(directory)/\(tool)"
                guard FileManager.default.isExecutableFile(atPath: path) else { continue }
                if (try? run([path, "exec", container, "true"]))?.status == 0 { return [path, "exec", container] }
            }
        }
        return nil
    }()

    @discardableResult
    static func run(_ arguments: [String], environment: [String: String]? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Runs a shell command as root inside the container.
    @discardableResult
    static func inContainer(_ command: String) throws -> (status: Int32, output: String) {
        guard let exec = containerExec else { throw SetupError("no container exec command") }
        return try run(exec + ["sh", "-c", command])
    }

    /// Shapes the container's traffic. Under rootless podman the port forwarder runs inside
    /// the container's network namespace and reaches mosh-server over `lo` (both directions);
    /// under Docker the replies leave through the default route's device. So: both.
    static func setNetem(_ rule: String?) throws {
        let devices = "lo $(ip -o route show default | awk '{print $5; exit}')"
        if let rule {
            try inContainer("for d in \(devices); do tc qdisc replace dev $d root netem \(rule) || exit 1; done")
        } else {
            try inContainer("for d in \(devices); do tc qdisc del dev $d root 2>/dev/null; done; true")
        }
    }
}

/// Collects a transport's output (raw and as a screen), states and link status.
final class MoshRecorder: Sendable {
    private struct State {
        var bytes: [UInt8] = []
        var screen: TestScreen
        var states: [TransportState] = []
        var links: [MoshLinkStatus] = []
    }

    private let state: Locked<State>

    init(_ transport: MoshTransport, cols: Int = 80, rows: Int = 24) {
        let state = Locked(State(screen: TestScreen(cols: cols, rows: rows)))
        self.state = state
        let output = transport.output
        let states = transport.state
        let links = transport.linkStatus
        Task {
            for await chunk in output {
                state.withLock {
                    $0.bytes.append(contentsOf: chunk)
                    $0.screen.feed(chunk)
                }
            }
        }
        Task { for await next in states { state.withLock { $0.states.append(next) } } }
        Task { for await next in links { state.withLock { $0.links.append(next) } } }
    }

    var raw: String { self.state.withLock { String(decoding: $0.bytes, as: UTF8.self) } }
    var byteCount: Int { self.state.withLock { $0.bytes.count } }
    var screen: TestScreen { self.state.withLock { $0.screen } }
    var lines: [String] { self.screen.lines }
    var states: [TransportState] { self.state.withLock { $0.states } }
    var links: [MoshLinkStatus] { self.state.withLock { $0.links } }

    /// Tell the screen model about a size the test requested.
    func resizeScreen(cols: Int, rows: Int) {
        self.state.withLock { $0.screen.resize(cols: cols, rows: rows) }
    }

    func wait(timeout: Duration = .seconds(10), _ condition: @Sendable (MoshRecorder) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(self) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(self)
    }

    /// Waits until some row of the screen contains `needle`.
    func waitForScreen(_ needle: String, timeout: Duration = .seconds(10)) async -> Bool {
        await self.wait(timeout: timeout) { $0.lines.contains { $0.contains(needle) } }
    }

    /// Waits until the shell shows an empty prompt on the last used row.
    func waitForPrompt(timeout: Duration = .seconds(10)) async -> Bool {
        await self.wait(timeout: timeout) { $0.screen.lastLine.hasSuffix("$") }
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        self.lock.withLock { body(&self.value) }
    }
}

/// A UDP relay in front of `mosh-server` that drops and delays datagrams in both directions:
/// loss tests that need no privileges and no container access.
final class LossyRelay: Sendable {
    struct Settings: Sendable {
        var loss: Double
        var delay: TimeAmount
        /// Drops everything (a firewall that silently discards UDP).
        var blackhole = false
    }

    private struct State {
        var settings: Settings
        var client: SocketAddress?
        var forwarded = 0
        var dropped = 0
    }

    private let state: Locked<State>
    private let downstream: any Channel
    private let upstream: any Channel
    let port: Int

    /// - Parameter tap: sees every datagram as it arrives at the relay (`toServer` says from
    ///   which side), before loss and delay. For traces; must be fast.
    init(
        serverHost: String, serverPort: Int, settings: Settings,
        tap: (@Sendable (_ toServer: Bool, _ datagram: [UInt8]) -> Void)? = nil
    ) async throws {
        let state = Locked(State(settings: settings))
        self.state = state
        let server = try SocketAddress(ipAddress: serverHost, port: serverPort)
        let group = MultiThreadedEventLoopGroup.singleton
        let box = Locked<(any Channel)?>(nil)

        // Towards the server: one unconnected socket; replies go back to the last client address.
        let upstream = try await DatagramBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        RelayHandler { envelope, loop in
                            tap?(false, Array(envelope.data.readableBytesView))
                            guard let downstream = box.withLock({ $0 }),
                                let client = state.withLock({ $0.client })
                            else { return }
                            LossyRelay.forward(envelope.data, to: client, on: downstream, loop: loop, state: state)
                        })
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let downstream = try await DatagramBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        RelayHandler { envelope, loop in
                            tap?(true, Array(envelope.data.readableBytesView))
                            state.withLock { $0.client = envelope.remoteAddress }
                            LossyRelay.forward(envelope.data, to: server, on: upstream, loop: loop, state: state)
                        })
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        box.withLock { $0 = downstream }
        self.upstream = upstream
        self.downstream = downstream
        self.port = downstream.localAddress?.port ?? 0
    }

    private static func forward(
        _ data: ByteBuffer, to address: SocketAddress, on channel: any Channel, loop: any EventLoop, state: Locked<State>
    ) {
        let (drop, delay) = state.withLock { state -> (Bool, TimeAmount) in
            let drop = state.settings.blackhole || Double.random(in: 0..<1) < state.settings.loss
            if drop { state.dropped += 1 } else { state.forwarded += 1 }
            return (drop, state.settings.delay)
        }
        guard !drop else { return }
        loop.scheduleTask(in: delay) {
            channel.writeAndFlush(AddressedEnvelope(remoteAddress: address, data: data), promise: nil)
        }
    }

    func update(_ change: @Sendable (inout Settings) -> Void) {
        self.state.withLock { change(&$0.settings) }
    }

    var counters: (forwarded: Int, dropped: Int) { self.state.withLock { ($0.forwarded, $0.dropped) } }

    func close() async {
        try? await self.downstream.close()
        try? await self.upstream.close()
    }

    private final class RelayHandler: ChannelInboundHandler {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        private let onDatagram: @Sendable (AddressedEnvelope<ByteBuffer>, any EventLoop) -> Void

        init(onDatagram: @escaping @Sendable (AddressedEnvelope<ByteBuffer>, any EventLoop) -> Void) {
            self.onDatagram = onDatagram
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            self.onDatagram(self.unwrapInboundIn(data), context.eventLoop)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {}
    }
}
