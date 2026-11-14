import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// Limits for a streaming command (``SSHConnection/execStream(_:stdin:options:)``).
public struct SSHExecStreamOptions: Sendable {
    /// Limit for opening the channel and starting the command. It does not limit how long
    /// the command runs afterwards.
    public var startTimeout: Duration
    /// Sent as `env` requests (see ``SSHTerminalConfig/environment``).
    public var environment: [SSHEnvironmentVariable]
    /// How much of the end of stderr is kept for ``SSHExecStreamResult/stderrTail``.
    public var stderrTailBytes: Int
    /// How many bytes of stdout may wait for the consumer before the channel stops reading.
    public var bufferBytes: Int

    public init(
        startTimeout: Duration = .seconds(15),
        environment: [SSHEnvironmentVariable] = [],
        stderrTailBytes: Int = 4096,
        bufferBytes: Int = 256 * 1024
    ) {
        self.startTimeout = startTimeout
        self.environment = environment
        self.stderrTailBytes = stderrTailBytes
        self.bufferBytes = bufferBytes
    }
}

/// How a streaming command ended.
///
/// stderr may hold terminal content or secrets, so the description shows sizes only. Do not
/// log `stderrTail`.
public struct SSHExecStreamResult: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// `nil` when the command was killed by a signal.
    public var exitStatus: Int?
    /// The signal name without `SIG` when the command was killed by a signal.
    public var exitSignal: String?
    /// The last ``SSHExecStreamOptions/stderrTailBytes`` bytes of stderr. It may start in the
    /// middle of a line or of a UTF-8 sequence.
    public var stderrTail: Data
    /// `true` when stderr was longer than the tail that was kept.
    public var stderrTruncated: Bool

    public init(exitStatus: Int?, exitSignal: String?, stderrTail: Data, stderrTruncated: Bool) {
        self.exitStatus = exitStatus
        self.exitSignal = exitSignal
        self.stderrTail = stderrTail
        self.stderrTruncated = stderrTruncated
    }

    /// The stderr tail decoded as UTF-8 (invalid sequences are replaced).
    public var stderrTailText: String { String(decoding: self.stderrTail, as: UTF8.self) }

    public var description: String {
        let status = self.exitStatus.map(String.init) ?? "none"
        let signal = self.exitSignal ?? "none"
        return "SSHExecStreamResult(exitStatus: \(status), exitSignal: \(signal), "
            + "stderrTail: \(self.stderrTail.count) bytes, stderrTruncated: \(self.stderrTruncated))"
    }

    public var debugDescription: String { self.description }
}

/// The stdout of a running remote command, chunk by chunk, for one consumer.
///
/// - Chunks are whatever has arrived since the last one was taken: their boundaries are
///   arbitrary (not lines, not the command's writes, and they may split a UTF-8 sequence).
/// - The sequence ends when the command has exited and all of its output was delivered;
///   ``result`` is set from then on.
/// - It throws a ``TransportError`` when the channel could not be opened or the command not
///   started (`.timeout(.command)`, `.channelOpenFailed`, `.channelRequestRefused`,
///   `.notConnected`), and when the channel or the connection went away before the command
///   reported an exit status or signal (`.channelClosed`, `.connectionLost`). Chunks that
///   arrived before the failure are delivered first.
/// - Cancelling the consuming task, calling ``cancel()`` or dropping the stream (and its
///   iterators) closes the channel. The sequence then ends without an error and ``result``
///   stays `nil`.
///
/// Back-pressure: nothing is dropped and nothing overflows. Once
/// ``SSHExecStreamOptions/bufferBytes`` bytes wait for the consumer, the channel stops
/// reading, the SSH receive window (2 MiB) fills up and the remote command blocks in its
/// write until the consumer has caught up. Memory is bounded by `bufferBytes` plus one
/// receive window. stderr travels on the same channel, so it is held back together with
/// stdout.
///
/// The stream keeps its ``SSHConnection`` open while it exists. Nothing is logged.
public final class SSHExecStream: AsyncSequence, Sendable {
    public typealias Element = Data

    private struct State {
        var result: SSHExecStreamResult?
        var cancelled = false
    }

    private let buffer: OutputBuffer
    private let end: @Sendable () async throws -> SessionEnd
    private let close: @Sendable () -> Void
    private let closedWithoutExit: @Sendable () -> TransportError
    private let state = NIOLockedValueBox(State())

    /// - Parameters:
    ///   - buffer: receives stdout; finished when the session is over, however it ends.
    ///   - end: waits for the session's end.
    ///   - close: closes the channel. Called at most once.
    ///   - closedWithoutExit: the error for a channel that closed without exit status.
    init(
        buffer: OutputBuffer,
        end: @escaping @Sendable () async throws -> SessionEnd,
        close: @escaping @Sendable () -> Void,
        closedWithoutExit: @escaping @Sendable () -> TransportError
    ) {
        self.buffer = buffer
        self.end = end
        self.close = close
        self.closedWithoutExit = closedWithoutExit
    }

    deinit {
        self.cancel()
    }

    /// How the command ended. `nil` while it runs, after a failure and after a cancellation.
    public var result: SSHExecStreamResult? {
        self.state.withLockedValue { $0.result }
    }

    /// Closes the channel and ends the sequence; output that was not consumed yet is
    /// discarded. Does nothing once the command has ended.
    ///
    /// Without a PTY, sshd only closes the command's pipes: the remote command ends when it
    /// next writes to stdout or stderr (SIGPIPE) or reads the end of its standard input. A
    /// command that does neither keeps running.
    public func cancel() {
        let first = self.state.withLockedValue { state -> Bool in
            if state.cancelled || state.result != nil { return false }
            state.cancelled = true
            return true
        }
        guard first else { return }
        self.buffer.finish()
        self.close()
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let stream: SSHExecStream

        public mutating func next() async throws -> Data? {
            try await self.stream.next()
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(stream: self)
    }

    private var isOver: Bool {
        self.state.withLockedValue { $0.cancelled || $0.result != nil }
    }

    private func next() async throws -> Data? {
        if self.isOver { return nil }
        if let chunk = await self.buffer.next() {
            return self.state.withLockedValue { $0.cancelled } ? nil : chunk
        }
        if Task.isCancelled {
            self.cancel()
            return nil
        }
        if self.isOver { return nil }

        // The buffer is finished: the session is over, or it never started.
        let end: SessionEnd
        do {
            end = try await self.end()
        } catch {
            if self.isOver { return nil }
            throw ErrorMapping.sessionError(error)
        }
        if self.isOver { return nil }
        guard end.exitStatus != nil || end.exitSignal != nil else {
            throw self.closedWithoutExit()
        }
        self.state.withLockedValue { state in
            state.result = SSHExecStreamResult(
                exitStatus: end.exitStatus,
                exitSignal: end.exitSignal,
                stderrTail: end.stderr,
                stderrTruncated: end.truncated
            )
        }
        return nil
    }
}

extension SSHConnection {
    /// Runs `command` on a fresh exec channel (no PTY) of this connection and yields its
    /// stdout chunks as they arrive, for commands that run long (`zellij subscribe`).
    ///
    /// Returns at once; the channel is opened in the background and a failure to open it is
    /// thrown by the stream. See ``SSHExecStream`` for how the stream ends, for cancellation
    /// and for back-pressure (channel reads are held back; nothing is dropped).
    ///
    /// ``SSHExecStreamOptions/startTimeout`` covers opening the channel and starting the
    /// command only. A command that runs for hours is fine; a dead connection is noticed by
    /// the connection's keepalive, which then fails the stream.
    ///
    /// - Parameter stdin: bytes for the command's standard input, followed by EOF. `nil`:
    ///   nothing is sent and the input stays open until the channel closes.
    public func execStream(
        _ command: String, stdin: Data? = nil, options: SSHExecStreamOptions = SSHExecStreamOptions()
    ) -> SSHExecStream {
        let buffer = OutputBuffer(highWatermark: max(1, options.bufferBytes))
        let request = SessionRequest(environment: options.environment, pty: nil, command: command, stdin: stdin)
        let session = self.openSession(
            request: request,
            sink: .streamStdout(buffer, stderrTail: max(0, options.stderrTailBytes)),
            timeout: TimeAmount(options.startTimeout),
            timeoutCovers: .setup,
            timeoutError: .timeout(.command)
        )
        // `ready` fails together with `ended`; the stream reports the failure of `ended`.
        session.ready.whenFailure { _ in }
        // A session that never got a channel handler has nobody else to finish the buffer.
        session.ended.whenComplete { _ in buffer.finish() }
        return SSHExecStream(
            buffer: buffer,
            end: { try await session.ended.get() },
            close: {
                // A channel that is still being set up is closed as soon as it is ready (or
                // by the start timeout).
                session.ready.whenSuccess { $0.close(promise: nil) }
            },
            closedWithoutExit: {
                // Holding the connection here also keeps it open for as long as the stream lives.
                if self.isActive { return .channelClosed }
                return self.context.failure ?? .connectionLost(detail: nil)
            }
        )
    }
}
