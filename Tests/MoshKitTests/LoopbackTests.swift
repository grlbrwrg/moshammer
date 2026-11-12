import Foundation
import NIOCore
import NIOPosix
import Testing
import Transport

@testable import MoshKit

/// The scripted server behind a real UDP socket on 127.0.0.1: end-to-end tests of
/// ``MoshTransport`` (socket, timers, state publishing) that need no container.
/// It echoes typed bytes back as host output.
final class LocalMoshServer: Sendable {
    private struct State {
        var server = ScriptedServer()
        var echoed = 0
        var sentState: UInt64 = 0
        var sentInput: UInt64 = 0
        var answeredOnce = false
        var paused = false
        var clientPorts: [Int] = []
    }

    private let state = Locked(State())
    private let channel: any Channel
    let port: Int
    var endpoint: MoshEndpoint { MoshEndpoint(host: "127.0.0.1", port: self.port, key: Data(ScriptedServer.key)) }

    init() async throws {
        let state = self.state
        self.channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Handler(state: state))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.port = self.channel.localAddress?.port ?? 0
    }

    var typed: [UInt8] { self.state.withLock { $0.server.typed } }
    var resizes: [[Int]] { self.state.withLock { $0.server.resizes.map { [$0.cols, $0.rows] } } }
    var receivedShutdown: Bool { self.state.withLock { $0.server.receivedShutdown } }
    /// The distinct source ports authentic client datagrams came from, in order of appearance.
    var clientPorts: [Int] { self.state.withLock { $0.clientPorts } }
    /// While paused, the server receives but never answers.
    func setPaused(_ paused: Bool) { self.state.withLock { $0.paused = paused } }

    /// Closes the socket: from then on the kernel answers with ICMP port unreachable.
    func stop() async {
        try? await self.channel.close()
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        private let state: Locked<State>

        init(state: Locked<State>) {
            self.state = state
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let envelope = self.unwrapInboundIn(data)
            var buffer = envelope.data
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            let replies: [[UInt8]] = self.state.withLock { state in
                guard let instruction = state.server.receive(bytes) else { return [] }
                // Roaming: answer to wherever the newest authentic datagram came from.
                if let port = envelope.remoteAddress.port, state.clientPorts.last != port { state.clientPorts.append(port) }
                guard !state.paused else { return [] }
                if instruction.newNumber == TransportInstruction.shutdownNumber {
                    return state.server.frame(ackShutdown: true)
                }
                let typed = state.server.typed
                if typed.count > state.echoed {
                    state.server.produce(Array(typed[state.echoed...]))
                    state.echoed = typed.count
                }
                let behind = state.server.newestState != state.server.clientAcked
                guard behind || state.server.newestInput != state.sentInput || !state.answeredOnce else { return [] }
                state.answeredOnce = true
                state.sentInput = state.server.newestInput
                state.sentState = state.server.newestState
                return state.server.frame()
            }
            for reply in replies {
                var out = context.channel.allocator.buffer(capacity: reply.count)
                out.writeBytes(reply)
                context.writeAndFlush(self.wrapOutboundOut(AddressedEnvelope(remoteAddress: envelope.remoteAddress, data: out)), promise: nil)
            }
        }

        typealias OutboundOut = AddressedEnvelope<ByteBuffer>
    }
}

/// Polls `condition` until it holds or `timeout` passed.
private func eventually(timeout: Duration = .seconds(10), _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return condition()
}

/// A session clock that a test can move forward, as a suspension of the process does.
final class JumpClock: Sendable {
    private let epoch = ContinuousClock.now
    private let offset = Locked<UInt64>(0)

    var now: UInt64 { (ContinuousClock.now - self.epoch).milliseconds + self.offset.withLock { $0 } }

    func jump(_ duration: Duration) {
        self.offset.withLock { $0 += duration.milliseconds }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LoopbackTests {
    @Test func sessionOverARealSocket() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(endpoint: server.endpoint, cols: 90, rows: 33)
        let recorder = MoshRecorder(transport, cols: 90, rows: 33)
        #expect(transport.currentState == .idle)
        await #expect(throws: TransportError.notConnected) { try await transport.write(Data("x".utf8)) }
        #expect(await transport.snapshot() == nil)

        try await transport.connect()
        #expect(transport.currentState == .connected)
        #expect(server.resizes == [[90, 33]])
        try await transport.write(Data("hello ".utf8))
        try await transport.write(Data("wörld".utf8))
        #expect(await recorder.wait { $0.raw.contains("hello wörld") })
        #expect(server.typed == Array("hello wörld".utf8))
        try await transport.resize(cols: 100, rows: 40)
        #expect(await recorder.wait { _ in server.resizes == [[90, 33], [100, 40]] })

        let snapshot = try #require(await transport.snapshot())
        #expect(snapshot.port == server.port)
        #expect(snapshot.host == "127.0.0.1")
        #expect(snapshot.cols == 100)

        await transport.close()
        #expect(server.receivedShutdown)
        #expect(transport.currentState == .disconnected(.closedByUser))
        #expect(await recorder.wait { $0.states == [.connecting, .connected, .disconnected(.closedByUser)] })
        #expect(recorder.links == [.inContact])
        await server.stop()
    }

    /// PLAN M10: the output of a Mosh session is bounded. While the consumer does not read,
    /// the session stops taking datagrams at the backlog limit; when it reads again the
    /// server's retransmission brings the rest, with nothing lost and nothing doubled.
    @Test func aStalledConsumerBoundsTheOutputAndLosesNothing() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(
            endpoint: server.endpoint, options: MoshOptions(outputBacklogLimit: 8))
        try await transport.connect()

        // Nobody reads `output` yet. Each write is echoed as host output.
        let pieces = (0..<12).map { index in String(repeating: Character(UnicodeScalar(UInt8(97 + index))), count: 6) }
        for piece in pieces {
            try await transport.write(Data(piece.utf8))
            try await Task.sleep(for: .milliseconds(120))
        }
        let all = pieces.joined()
        #expect(await eventually { server.typed.count == all.utf8.count })

        // Now the consumer shows up. The backlog it finds is at most the limit plus the
        // update that crossed it; everything else arrives afterwards, in order.
        let collected = Locked(Data())
        let first = Locked<Int?>(nil)
        let reader = Task {
            for await chunk in transport.output {
                first.withLock { if $0 == nil { $0 = chunk.count } }
                collected.withLock { $0.append(chunk) }
            }
        }
        // Input makes the scripted server answer (it only speaks when spoken to).
        try await transport.write(Data("!".utf8))
        #expect(await eventually(timeout: .seconds(20)) { collected.withLock { $0 } == Data((all + "!").utf8) })
        let firstChunk = try #require(first.withLock { $0 })
        #expect(firstChunk < all.utf8.count)

        await transport.close()
        await reader.value
        #expect(collected.withLock { $0 } == Data((all + "!").utf8))
    }

    @Test func inboundBudgetDropsWhatDoesNotFit() {
        let budget = InboundBudget(limit: 100)
        #expect(budget.reserve(60))
        #expect(!budget.reserve(41))
        #expect(budget.bytesInUse == 60)
        #expect(budget.reserve(40))
        budget.release(60)
        #expect(budget.reserve(60))
        budget.release(1000)
        #expect(budget.bytesInUse == 0)
    }

    @Test func rebindUsesANewLocalPortAndTheSessionGoesOn() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(endpoint: server.endpoint)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        try await transport.write(Data("one".utf8))
        #expect(await recorder.wait { $0.raw.contains("one") })
        #expect(server.clientPorts.count == 1)

        await transport.rebind()
        // The rebind itself announces the new address (no input needed).
        #expect(await recorder.wait { _ in server.clientPorts.count == 2 })
        try await transport.write(Data("two".utf8))
        #expect(await recorder.wait { $0.raw.contains("onetwo") })
        await transport.rebind()
        try await transport.write(Data("three".utf8))
        #expect(await recorder.wait { $0.raw.contains("onetwothree") })
        #expect(Set(server.clientPorts).count == 3)
        #expect(server.typed == Array("onetwothree".utf8))
        await transport.close()
        await server.stop()
    }

    @Test func closedPortIsReportedAsUnreachableQuickly() async throws {
        // A port that was just free: nothing listens there, the kernel answers with ICMP.
        let placeholder = try await LocalMoshServer()
        let endpoint = placeholder.endpoint
        await placeholder.stop()

        let transport = MoshTransport(endpoint: endpoint, options: MoshOptions(udpConnectTimeout: .seconds(6)))
        let start = ContinuousClock.now
        await #expect(throws: TransportError.connectionRefused) { try await transport.connect() }
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(transport.failure == .udpUnreachable(.portUnreachable))
        #expect(transport.currentState == .failed(.connectionRefused))
    }

    @Test func aServerThatDisappearsEndsTheSession() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(endpoint: server.endpoint)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        try await transport.write(Data("x".utf8))
        #expect(await recorder.wait { $0.raw.contains("x") })
        await server.stop()
        // The next datagrams are refused; one refusal is not enough, a second after a second is.
        try await transport.write(Data("y".utf8))
        #expect(await recorder.wait(timeout: .seconds(8)) { $0.states.last?.isTerminal == true })
        #expect(recorder.states.last == .disconnected(.connectionLost(detail: "the Mosh server is gone")))
        #expect(transport.failure == .serverGone)
        await #expect(throws: TransportError.notConnected) { try await transport.write(Data("z".utf8)) }
    }

    @Test func silenceIsReportedAsNoContactAndContactComesBack() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(endpoint: server.endpoint, options: MoshOptions(noContactThreshold: .seconds(1)))
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        server.setPaused(true)
        #expect(await recorder.wait(timeout: .seconds(4)) { $0.links == [.inContact, .noContact] })
        // Still connected: Mosh sessions outlive outages.
        #expect(transport.currentState == .connected)
        #expect(transport.currentLinkStatus == .noContact)
        let silence = try #require(await transport.timeSinceLastContact())
        #expect(silence >= .seconds(1))
        try await transport.write(Data("typed while offline".utf8))

        server.setPaused(false)
        // The client keeps retransmitting; the first answer restores contact and the input arrives once.
        #expect(await recorder.wait(timeout: .seconds(8)) { $0.links == [.inContact, .noContact, .inContact] })
        #expect(await recorder.wait { $0.raw.contains("typed while offline") })
        #expect(server.typed == Array("typed while offline".utf8))
        await transport.close()
        await server.stop()
    }

    // MARK: Waking up (the process was suspended: the clock jumps)

    @Test func aSuspensionIsNotSilenceAndTheServerIsAskedAtOnce() async throws {
        let server = try await LocalMoshServer()
        let clock = JumpClock()
        var options = MoshOptions(noContactThreshold: .seconds(2), silenceTimeout: .seconds(4))
        options.clockForTesting = { clock.now }
        let transport = MoshTransport(endpoint: server.endpoint, options: options)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        try await transport.write(Data("before".utf8))
        #expect(await recorder.wait { $0.raw.contains("before") })
        #expect(server.resizes == [[80, 24]])

        // An hour asleep. The app's return to the foreground calls `rebind()`.
        clock.jump(.seconds(3600))
        let woke = ContinuousClock.now
        await transport.rebind()
        // Not an hour of silence, and nothing ends…
        let silence = try #require(await transport.timeSinceLastContact())
        #expect(silence < .seconds(1))
        #expect(transport.currentState == .connected)
        // …the server hears a new input state (the size it has, again) from a new port,
        // which is what it answers at once, and the answer arrives.
        #expect(await recorder.wait(timeout: .seconds(2)) { _ in server.resizes.count >= 2 && server.clientPorts.count >= 2 })
        #expect(server.resizes.allSatisfy { $0 == [80, 24] })
        try await transport.write(Data(" after".utf8))
        #expect(await recorder.wait(timeout: .seconds(2)) { $0.raw.contains("before after") })
        #expect(ContinuousClock.now - woke < .seconds(2))
        try await Task.sleep(for: .milliseconds(300))
        #expect(recorder.links == [.inContact])
        #expect(transport.currentState == .connected)
        await transport.close()
        await server.stop()
    }

    @Test func afterASuspensionSilenceCountsFromTheWakeUp() async throws {
        let server = try await LocalMoshServer()
        let clock = JumpClock()
        var options = MoshOptions(noContactThreshold: .seconds(5))
        options.clockForTesting = { clock.now }
        let transport = MoshTransport(endpoint: server.endpoint, options: options)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        // The server is unreachable when the process wakes up.
        server.setPaused(true)
        clock.jump(.seconds(600))
        let woke = ContinuousClock.now
        await transport.rebind()
        try await Task.sleep(for: .milliseconds(1500))
        #expect(recorder.links == [.inContact])
        // "No contact" 3 s after waking up, with 3 s of silence, not 10 minutes.
        #expect(await recorder.wait(timeout: .seconds(4)) { $0.links == [.inContact, .noContact] })
        let reportedAfter = ContinuousClock.now - woke
        #expect(reportedAfter >= .milliseconds(2900) && reportedAfter < .seconds(5))
        let silence = try #require(await transport.timeSinceLastContact())
        #expect(silence >= .milliseconds(2900) && silence < .seconds(10))
        server.setPaused(false)
        #expect(await recorder.wait(timeout: .seconds(5)) { $0.links == [.inContact, .noContact, .inContact] })
        await transport.close()
        await server.stop()
    }

    @Test func aConnectCutOffByASuspensionGetsItsTimeAgain() async throws {
        let server = try await LocalMoshServer()
        server.setPaused(true)
        let clock = JumpClock()
        var options = MoshOptions(udpConnectTimeout: .seconds(4))
        options.clockForTesting = { clock.now }
        let transport = MoshTransport(endpoint: server.endpoint, options: options)
        async let connected: Void = transport.connect()
        try await Task.sleep(for: .milliseconds(300))
        // Suspended while waiting for the first answer, for longer than the timeout. Before,
        // the connect failed the moment the process ran again ("UDP blocked?" → SSH fallback).
        clock.jump(.seconds(60))
        try await Task.sleep(for: .milliseconds(1500))
        #expect(transport.currentState == .connecting)
        server.setPaused(false)
        try await connected
        #expect(transport.currentState == .connected)
        await transport.close()
        await server.stop()
    }

    @Test func silenceTimeoutEndsTheSessionWhenConfigured() async throws {
        let server = try await LocalMoshServer()
        let options = MoshOptions(noContactThreshold: .seconds(1), silenceTimeout: .seconds(2))
        let transport = MoshTransport(endpoint: server.endpoint, options: options)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        server.setPaused(true)
        #expect(await recorder.wait(timeout: .seconds(6)) { $0.states.last == .disconnected(.keepaliveTimeout) })
        #expect(transport.failure == .silenceTimeout)
        #expect(recorder.links == [.inContact, .noContact])
        await server.stop()
    }

    @Test func detachKeepsTheServerAndResumeContinues() async throws {
        let server = try await LocalMoshServer()
        let transport = MoshTransport(endpoint: server.endpoint)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        try await transport.write(Data("first".utf8))
        #expect(await recorder.wait { $0.raw.contains("first") })
        let snapshot = try #require(await transport.detach())
        #expect(!server.receivedShutdown)
        #expect(transport.currentState == .disconnected(.closedByUser))

        let resumed = MoshTransport.resume(from: snapshot, cols: 80, rows: 24)
        let resumedRecorder = MoshRecorder(resumed)
        try await resumed.connect()
        try await resumed.write(Data("second".utf8))
        #expect(await resumedRecorder.wait { _ in server.typed == Array("firstsecond".utf8) })
        // The scripted server marks its repaints; the one for the real size reaches the output.
        #expect(await resumedRecorder.wait { $0.raw.contains("<repaint 80x24>") })
        #expect(!resumedRecorder.raw.contains("<repaint 80x25>"))
        await resumed.close()
        #expect(server.receivedShutdown)
        await server.stop()
    }

    @Test func closeBeforeAndDuringConnect() async throws {
        let idle = MoshTransport(endpoint: MoshEndpoint(host: "127.0.0.1", port: 9, key: Data(count: 16)))
        await idle.close()
        #expect(idle.currentState == .failed(.cancelled))
        await #expect(throws: TransportError.alreadyStarted) { try await idle.connect() }

        // A server that never answers; close() while connect() waits.
        let server = try await LocalMoshServer()
        server.setPaused(true)
        let transport = MoshTransport(endpoint: server.endpoint, options: MoshOptions(udpConnectTimeout: .seconds(30)))
        let connecting = Task { try await transport.connect() }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        await transport.close()
        await #expect(throws: TransportError.self) { try await connecting.value }
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(transport.currentState.isTerminal)
        await server.stop()

        let invalid = MoshTransport(endpoint: MoshEndpoint(host: "127.0.0.1", port: 9, key: Data([1, 2, 3])))
        await #expect(throws: TransportError.self) { try await invalid.connect() }
        let unresolvable = MoshTransport(endpoint: MoshEndpoint(host: "no-such-host.invalid", port: 9, key: Data(count: 16)))
        await #expect(throws: TransportError.dnsFailure(host: "no-such-host.invalid")) { try await unresolvable.connect() }
        #expect(unresolvable.failure == .addressResolutionFailed(host: "no-such-host.invalid"))
    }
}
