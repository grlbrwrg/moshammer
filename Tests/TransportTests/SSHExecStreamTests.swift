import Foundation
import Testing

@testable import Transport

/// A session end that the test completes by hand.
private final class PendingEnd: Sendable {
    private struct State {
        var result: Result<SessionEnd, TransportError>?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = LockedBox(State())

    func complete(_ result: Result<SessionEnd, TransportError>) {
        let waiters = self.state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.result = result
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func get() async throws -> SessionEnd {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = self.state.withLock { state -> Bool in
                if state.result != nil { return true }
                state.waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
        return try self.state.withLock { $0.result! }.get()
    }
}

/// An ``SSHExecStream`` without a channel behind it.
private struct Fixture {
    let buffer = OutputBuffer(highWatermark: 16)
    let end = PendingEnd()
    let closes = Counter()

    func stream() -> SSHExecStream {
        SSHExecStream(
            buffer: self.buffer,
            end: { [end] in try await end.get() },
            close: { [closes] in closes.increment() },
            closedWithoutExit: { .channelClosed }
        )
    }

    /// What the channel handler does when the channel goes away.
    func finish(_ result: Result<SessionEnd, TransportError>) {
        self.buffer.finish()
        self.end.complete(result)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SSHExecStreamTests {
    @Test func yieldsChunksThenTheResult() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        var iterator = stream.makeAsyncIterator()

        _ = fixture.buffer.append(Data("one\n".utf8))
        #expect(try await iterator.next() == Data("one\n".utf8))
        #expect(stream.result == nil)

        _ = fixture.buffer.append(Data("two\n".utf8))
        var end = SessionEnd()
        end.exitStatus = 3
        end.stderr = Data("oops\n".utf8)
        end.truncated = true
        fixture.finish(.success(end))

        // What was buffered before the end is still delivered.
        #expect(try await iterator.next() == Data("two\n".utf8))
        #expect(try await iterator.next() == nil)
        let result = try #require(stream.result)
        #expect(result.exitStatus == 3)
        #expect(result.exitSignal == nil)
        #expect(result.stderrTail == Data("oops\n".utf8))
        #expect(result.stderrTruncated)
        // The end is stable.
        #expect(try await iterator.next() == nil)
    }

    @Test func aWaitingConsumerGetsTheNextChunk() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        async let first = Self.first(of: stream)
        try await Task.sleep(for: .milliseconds(50))
        _ = fixture.buffer.append([7])
        #expect(try await first == Data([7]))
    }

    private static func first(of stream: SSHExecStream) async throws -> Data? {
        var iterator = stream.makeAsyncIterator()
        return try await iterator.next()
    }

    @Test func signalCountsAsAnEnd() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        var end = SessionEnd()
        end.exitSignal = "TERM"
        fixture.finish(.success(end))
        for try await _ in stream {}
        #expect(stream.result?.exitSignal == "TERM")
        #expect(stream.result?.exitStatus == nil)
    }

    @Test func channelFailureIsThrownAfterTheBufferedChunks() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        var iterator = stream.makeAsyncIterator()
        _ = fixture.buffer.append([1])
        fixture.finish(.failure(.timeout(.command)))
        #expect(try await iterator.next() == Data([1]))
        await #expect(throws: TransportError.timeout(.command)) { _ = try await iterator.next() }
        #expect(stream.result == nil)
    }

    @Test func aChannelThatClosesWithoutExitStatusIsAFailure() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        fixture.finish(.success(SessionEnd()))
        await #expect(throws: TransportError.channelClosed) {
            for try await _ in stream {}
        }
        #expect(stream.result == nil)
    }

    @Test func cancellingTheConsumerClosesTheChannelAndEndsTheStream() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        let consumer = Task { () -> Int in
            var chunks = 0
            for try await _ in stream { chunks += 1 }
            return chunks
        }
        _ = fixture.buffer.append([1])
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.closes.value == 0)
        consumer.cancel()
        #expect(try await consumer.value == 1)
        #expect(fixture.closes.value == 1)
        #expect(stream.result == nil)
    }

    @Test func cancelEndsTheStreamWithoutAnError() async throws {
        let fixture = Fixture()
        let stream = fixture.stream()
        let consumer = Task { () -> Int in
            var chunks = 0
            for try await _ in stream { chunks += 1 }
            return chunks
        }
        try await Task.sleep(for: .milliseconds(50))
        stream.cancel()
        // The channel then closes without an exit status: not reported as a failure.
        fixture.finish(.success(SessionEnd()))
        #expect(try await consumer.value == 0)
        #expect(fixture.closes.value == 1)
        stream.cancel()
        #expect(fixture.closes.value == 1)
        #expect(stream.result == nil)
    }

    @Test func droppingTheStreamClosesTheChannel() async throws {
        let fixture = Fixture()
        do {
            let stream = fixture.stream()
            var iterator = stream.makeAsyncIterator()
            _ = fixture.buffer.append([1])
            #expect(try await iterator.next() == Data([1]))
            #expect(fixture.closes.value == 0)
        }
        #expect(fixture.closes.value == 1)
    }

    @Test func resultDescriptionShowsSizesOnly() {
        let result = SSHExecStreamResult(
            exitStatus: 1, exitSignal: nil, stderrTail: Data("secret".utf8), stderrTruncated: false)
        #expect(!result.description.contains("secret"))
        #expect(!result.debugDescription.contains("secret"))
        #expect(result.description.contains("6 bytes"))
        #expect(result.stderrTailText == "secret")
    }

    @Test func stderrTailKeepsTheLastBytes() {
        var tail = Data()
        #expect(!SessionHandler.appendKeepingTail(Array("abc".utf8), to: &tail, limit: 5))
        #expect(tail == Data("abc".utf8))
        #expect(SessionHandler.appendKeepingTail(Array("defg".utf8), to: &tail, limit: 5))
        #expect(tail == Data("cdefg".utf8))
        // Indices start at zero again after dropping the front.
        #expect(tail.startIndex == 0)
        #expect(SessionHandler.appendKeepingTail(Array("0123456789".utf8), to: &tail, limit: 5))
        #expect(tail == Data("56789".utf8))
        #expect(!SessionHandler.appendKeepingTail([], to: &tail, limit: 5))

        var none = Data()
        #expect(SessionHandler.appendKeepingTail([1], to: &none, limit: 0))
        #expect(none.isEmpty)
    }
}

// MARK: - Against the test server

@Suite(.enabled(if: Interop.enabled), .serialized, .timeLimit(.minutes(2)))
struct SSHExecStreamInteropTests {
    private static func connect() async throws -> SSHConnection {
        try await SSHConnection.connect(
            Interop.config([try Interop.ed25519()]),
            hostKeyVerifier: Interop.trustingVerifier()
        )
    }

    /// Reads until the first line is complete and returns it without the newline.
    private static func firstLine(_ iterator: inout SSHExecStream.AsyncIterator) async throws -> String {
        var bytes = Data()
        while !bytes.contains(UInt8(ascii: "\n")), let chunk = try await iterator.next() {
            bytes.append(chunk)
        }
        let line = bytes.prefix { $0 != UInt8(ascii: "\n") }
        return String(decoding: line, as: UTF8.self)
    }

    /// Polls with `kill -0` until the remote process is gone.
    private static func processEnds(
        _ pid: Int, on connection: SSHConnection, within timeout: Duration = .seconds(5)
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let probe = try await connection.exec("kill -0 \(pid) 2>/dev/null; echo $?")
            if probe.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) != "0" { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test func outputArrivesWhileTheCommandRuns() async throws {
        let connection = try await Self.connect()
        let clock = ContinuousClock()
        let start = clock.now
        let stream = connection.execStream("for i in 1 2 3; do echo line $i; sleep 0.3; done")

        var arrivals: [Duration] = []
        var received = Data()
        for try await chunk in stream {
            arrivals.append(clock.now - start)
            received.append(chunk)
        }
        let finished = clock.now - start

        #expect(String(decoding: received, as: UTF8.self) == "line 1\nline 2\nline 3\n")
        #expect(arrivals.count >= 2)
        // The command runs for 0.9 s; its first line is here long before that.
        let first = try #require(arrivals.first)
        #expect(finished >= .milliseconds(850))
        #expect(finished - first >= .milliseconds(500))
        #expect(stream.result?.exitStatus == 0)
        #expect(stream.result?.stderrTail.isEmpty == true)
        await connection.close()
    }

    @Test func cancellingTheConsumerEndsAnEndlessCommand() async throws {
        let connection = try await Self.connect()
        let stream = connection.execStream("echo $$; while :; do echo x; sleep 0.2; done")
        let pids = LockedBox<Int?>(nil)
        let consumer = Task {
            var iterator = stream.makeAsyncIterator()
            let pid = Int(try await Self.firstLine(&iterator))
            pids.withLock { $0 = pid }
            while try await iterator.next() != nil {}
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while pids.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try #require(pids.withLock { $0 })
        // It runs, and keeps running while somebody reads.
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await connection.exec("kill -0 \(pid); echo $?").stdoutText == "0\n")

        consumer.cancel()
        try await consumer.value
        #expect(stream.result == nil)
        // The loop dies on the closed pipe at its next `echo`.
        #expect(try await Self.processEnds(pid, on: connection))
        // Only the channel was closed, not the connection.
        #expect(connection.isActive)
        await connection.close()
    }

    @Test func droppingTheStreamEndsTheCommand() async throws {
        let connection = try await Self.connect()
        let pid: Int
        do {
            let stream = connection.execStream("echo $$; while :; do echo x; sleep 0.2; done")
            var iterator = stream.makeAsyncIterator()
            pid = try #require(Int(try await Self.firstLine(&iterator)))
        }
        #expect(try await Self.processEnds(pid, on: connection))
        await connection.close()
    }

    /// A command that writes nothing does not notice the closed channel. Tying it to the
    /// standard input (which sshd closes with the channel) ends it all the same.
    @Test func aSilentCommandCanBeEndedThroughItsStandardInput() async throws {
        let connection = try await Self.connect()
        let stream = connection.execStream("sleep 300 & echo $!; cat >/dev/null; kill $!")
        var iterator = stream.makeAsyncIterator()
        let pid = try #require(Int(try await Self.firstLine(&iterator)))
        #expect(try await connection.exec("kill -0 \(pid); echo $?").stdoutText == "0\n")
        stream.cancel()
        #expect(try await iterator.next() == nil)
        #expect(try await Self.processEnds(pid, on: connection))
        await connection.close()
    }

    @Test func exitStatusSignalAndStderrTailAreReportedAfterTheEnd() async throws {
        let connection = try await Self.connect()

        let failing = connection.execStream("echo out; echo err >&2; exit 7")
        var output = Data()
        for try await chunk in failing {
            #expect(failing.result == nil)
            output.append(chunk)
        }
        #expect(String(decoding: output, as: UTF8.self) == "out\n")
        let result = try #require(failing.result)
        #expect(result.exitStatus == 7)
        #expect(result.exitSignal == nil)
        #expect(result.stderrTailText == "err\n")
        #expect(!result.stderrTruncated)

        // Only the end of a long stderr is kept.
        let noisy = connection.execStream(
            "head -c 100000 /dev/zero | tr '\\0' e >&2; echo END >&2; exit 3",
            options: SSHExecStreamOptions(stderrTailBytes: 16)
        )
        for try await _ in noisy {}
        let tail = try #require(noisy.result)
        #expect(tail.exitStatus == 3)
        #expect(tail.stderrTailText == "eeeeeeeeeeeeEND\n")
        #expect(tail.stderrTruncated)

        let missing = connection.execStream("definitely-not-a-command-moshammer")
        for try await _ in missing {}
        #expect(missing.result?.exitStatus == 127)

        let killed = connection.execStream("kill -TERM $$; sleep 5")
        for try await _ in killed {}
        #expect(killed.result?.exitStatus == nil)
        #expect(killed.result?.exitSignal == "TERM")
        await connection.close()
    }

    @Test func standardInputIsDeliveredWithEOF() async throws {
        let connection = try await Self.connect()
        let input = Data("héllo\nworld".utf8)
        let stream = connection.execStream("cat", stdin: input)
        var output = Data()
        for try await chunk in stream { output.append(chunk) }
        #expect(output == input)
        #expect(stream.result?.exitStatus == 0)

        let empty = connection.execStream("wc -c", stdin: Data())
        var count = Data()
        for try await chunk in empty { count.append(chunk) }
        #expect(String(decoding: count, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        await connection.close()
    }

    @Test func slowConsumerHoldsTheCommandBack() async throws {
        let connection = try await Self.connect()
        let total = 16 * 1024 * 1024
        let highWatermark = 64 * 1024
        let stream = connection.execStream(
            "head -c \(total) /dev/zero | tr '\\0' x",
            options: SSHExecStreamOptions(bufferBytes: highWatermark)
        )
        var iterator = stream.makeAsyncIterator()
        // Nobody reads for a while: at most the watermark plus one receive window waits here.
        try await Task.sleep(for: .seconds(2))
        let first = try #require(try await iterator.next())
        let receiveWindow = 2 * 1024 * 1024
        #expect(first.count >= highWatermark)
        #expect(first.count <= highWatermark + receiveWindow + 64 * 1024)

        var received = first.count
        while let chunk = try await iterator.next() { received += chunk.count }
        #expect(received == total)
        #expect(stream.result?.exitStatus == 0)
        await connection.close()
    }

    @Test func theTimeoutCoversOnlyTheStart() async throws {
        let connection = try await Self.connect()
        let stream = connection.execStream(
            "sleep 2; echo done", options: SSHExecStreamOptions(startTimeout: .seconds(1)))
        var output = Data()
        for try await chunk in stream { output.append(chunk) }
        #expect(String(decoding: output, as: UTF8.self) == "done\n")
        #expect(stream.result?.exitStatus == 0)
        await connection.close()
    }

    @Test func aLostConnectionFailsTheStream() async throws {
        let connection = try await Self.connect()
        let stream = connection.execStream("echo ready; sleep 30")
        var iterator = stream.makeAsyncIterator()
        #expect(try await Self.firstLine(&iterator) == "ready")
        await connection.close()
        await #expect(throws: TransportError.self) { _ = try await iterator.next() }
        #expect(stream.result == nil)

        // And a stream on a closed connection fails at its first read.
        let late = connection.execStream("echo never")
        await #expect(throws: TransportError.self) {
            for try await _ in late {}
        }
    }
}
