import Foundation
import Testing

@testable import Transport

/// `#expect` cannot call mutating members, so the tests drive the machine through a class.
private final class Machine {
    private var machine = TransportStateMachine()
    var state: TransportState { self.machine.state }
    func transition(to next: TransportState) -> Bool { self.machine.transition(to: next) }
}

@Suite struct TransportStateTests {
    @Test func happyPath() {
        let machine = Machine()
        #expect(machine.state == .idle)
        #expect(machine.transition(to: .connecting))
        #expect(machine.transition(to: .authenticating))
        #expect(machine.transition(to: .connected))
        #expect(machine.transition(to: .disconnected(.remoteClosed(exitStatus: 0))))
        #expect(machine.state == .disconnected(.remoteClosed(exitStatus: 0)))
    }

    @Test func finalStatesAbsorb() {
        let finals: [TransportState] = [.disconnected(.closedByUser), .failed(.authenticationFailed)]
        let all: [TransportState] = [
            .idle, .connecting, .authenticating, .connected,
            .disconnected(.connectionLost(detail: nil)), .failed(.connectionRefused),
        ]
        for final in finals {
            #expect(final.isTerminal)
            for next in all {
                #expect(!TransportStateMachine.isAllowed(from: final, to: next))
            }
        }
    }

    @Test func invalidTransitionsAreRejected() {
        let machine = Machine()
        #expect(!machine.transition(to: .authenticating))
        #expect(!machine.transition(to: .connected))
        #expect(!machine.transition(to: .failed(.cancelled)))
        #expect(machine.state == .idle)

        #expect(machine.transition(to: .connecting))
        #expect(!machine.transition(to: .connecting))
        #expect(!machine.transition(to: .connected))
        #expect(!machine.transition(to: .disconnected(.closedByUser)))
        #expect(machine.transition(to: .failed(.timeout(.connect))))
        #expect(machine.state == .failed(.timeout(.connect)))
    }

    @Test func failureIsOnlyReachableBeforeConnected() {
        #expect(TransportStateMachine.isAllowed(from: .connecting, to: .failed(.connectionRefused)))
        #expect(TransportStateMachine.isAllowed(from: .authenticating, to: .failed(.authenticationFailed)))
        #expect(!TransportStateMachine.isAllowed(from: .connected, to: .failed(.channelClosed)))
        #expect(TransportStateMachine.isAllowed(from: .connected, to: .disconnected(.keepaliveTimeout)))
        #expect(TransportStateMachine.isAllowed(from: .idle, to: .disconnected(.closedByUser)))
        #expect(!TransportStateMachine.isAllowed(from: .idle, to: .disconnected(.keepaliveTimeout)))
    }

    private func makeTransport(port: Int = 1) -> SSHTransport {
        SSHTransport(
            connection: SSHConnectionConfig(
                host: "127.0.0.1",
                port: port,
                user: "nobody",
                authMethods: [.password(.fixed("unused"))],
                connectTimeout: .seconds(5)
            ),
            hostKeyVerifier: TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore(), decideUnknownHost: nil)
        )
    }

    @Test func closeBeforeConnect() async {
        let transport = self.makeTransport()
        #expect(transport.currentState == .idle)
        await #expect(throws: TransportError.notConnected) { try await transport.write(Data([0x61])) }
        await #expect(throws: TransportError.notConnected) { try await transport.resize(cols: 80, rows: 24) }

        await transport.close()
        await transport.close()
        var states: [TransportState] = []
        for await state in transport.state { states.append(state) }
        #expect(states == [.disconnected(.closedByUser)])
        var chunks = 0
        for await _ in transport.output { chunks += 1 }
        #expect(chunks == 0)
        await #expect(throws: TransportError.alreadyStarted) { try await transport.connect() }
    }

    /// Loopback only, no server needed: nothing listens on port 1.
    @Test func closedPortFailsWithTypedError() async {
        let transport = self.makeTransport(port: 1)
        await #expect(throws: TransportError.connectionRefused) { try await transport.connect() }
        var states: [TransportState] = []
        for await state in transport.state { states.append(state) }
        #expect(states == [.connecting, .failed(.connectionRefused)])
        await #expect(throws: TransportError.alreadyStarted) { try await transport.connect() }
        await transport.close()
        #expect(transport.currentState == .failed(.connectionRefused))
    }

    #if canImport(Glibc)
    /// A local socket that accepts TCP connections and never says anything.
    @Test func silentServerTimesOut() async throws {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                bind(fd, pointer, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        try #require(bound)
        let port = Int(UInt16(bigEndian: address.sin_port))

        let transport = SSHTransport(
            connection: SSHConnectionConfig(
                host: "127.0.0.1",
                port: port,
                user: "nobody",
                authMethods: [.password(.fixed("unused"))],
                connectTimeout: .milliseconds(500)
            ),
            hostKeyVerifier: TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore(), decideUnknownHost: nil)
        )
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: TransportError.timeout(.connect)) { try await transport.connect() }
        #expect(clock.now - start < .seconds(5))
        #expect(transport.currentState == .failed(.timeout(.connect)))
    }
    #endif

    @Test func connectionWithoutAuthMethodsIsRejected() async {
        let config = SSHConnectionConfig(host: "127.0.0.1", port: 1, user: "nobody", authMethods: [])
        let verifier = TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore(), decideUnknownHost: nil)
        await #expect(throws: TransportError.invalidConfiguration(detail: "no authentication method")) {
            _ = try await SSHConnection.connect(config, hostKeyVerifier: verifier)
        }
    }

    @Test func startupCommandQuoting() {
        #expect(SSHStartupCommand("zellij attach -c main", runInLoginShell: false).execString == "zellij attach -c main")
        #expect(SSHStartupCommand("zellij attach -c main").execString == "exec $SHELL -lc 'zellij attach -c main'")
        #expect(SSHStartupCommand("echo 'a b'").execString == #"exec $SHELL -lc 'echo '\''a b'\'''"#)
    }

    @Test func descriptionsDoNotLeakSecrets() {
        let secret = "hunter2-secret"
        #expect(!String(describing: SSHPasswordProvider.fixed(secret)).contains(secret))
        #expect(!String(reflecting: SSHAuthMethod.password(.fixed(secret))).contains(secret))
        let result = SSHExecResult(
            stdout: Data("MOSH CONNECT 61001 \(secret)".utf8),
            stderr: Data(secret.utf8),
            exitStatus: 0,
            exitSignal: nil,
            truncated: false
        )
        #expect(!String(describing: result).contains(secret))
        #expect(!String(reflecting: result).contains(secret))
    }

    @Test func mismatchMessageNamesTheFingerprint() {
        let key = SSHHostKey(keyType: "ssh-ed25519", blob: Data(repeating: 9, count: 51))
        let error = TransportError.hostKeyMismatch(
            HostKeyMismatch(host: "h", port: 22, presented: key, knownFingerprints: ["SHA256:old"])
        )
        #expect(error.userMessage.contains(key.fingerprintSHA256))
        #expect(error.userMessage.contains("h:22"))
    }
}

@Suite struct OutputBufferTests {
    @Test func deliversInOrderAndCoalesces() async {
        let buffer = OutputBuffer(highWatermark: 100)
        #expect(buffer.append([1, 2]))
        #expect(buffer.append([3]))
        #expect(await buffer.next() == Data([1, 2, 3]))
        buffer.finish()
        #expect(await buffer.next() == nil)
    }

    @Test func pausesAtHighWatermarkAndDemandsAfterDrain() async {
        let buffer = OutputBuffer(highWatermark: 10)
        let demands = Counter()
        buffer.setDemand { demands.increment() }

        #expect(buffer.append(Array(repeating: 0, count: 9)))
        #expect(buffer.wantsMore)
        // Crossing the watermark tells the producer to stop reading.
        #expect(!buffer.append([0]))
        #expect(!buffer.wantsMore)
        #expect(demands.value == 0)

        #expect(await buffer.next()?.count == 10)
        #expect(demands.value == 1)
        #expect(buffer.wantsMore)
        #expect(buffer.bufferedByteCount == 0)
    }

    @Test func waitingConsumerIsResumedByProducerAndFinish() async {
        let buffer = OutputBuffer()
        async let first = buffer.next()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(buffer.append([42]))
        #expect(await first == Data([42]))

        async let second = buffer.next()
        try? await Task.sleep(for: .milliseconds(50))
        buffer.finish()
        #expect(await second == nil)
        #expect(!buffer.append([1]))
    }

    @Test func bufferedBytesSurviveFinish() async {
        let buffer = OutputBuffer()
        _ = buffer.append([1])
        buffer.finish()
        #expect(await buffer.next() == Data([1]))
        #expect(await buffer.next() == nil)
    }

    @Test func cancelledConsumerReturns() async {
        let buffer = OutputBuffer()
        let task = Task { await buffer.next() }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await task.value == nil)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { self.lock.withLock { self.count += 1 } }
    var value: Int { self.lock.withLock { self.count } }
}
