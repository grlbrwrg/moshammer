import Foundation
import NIOCore
import NIOSSH

/// What to start on a session channel.
struct SessionRequest: Sendable {
    struct PTY: Sendable {
        var term: String
        var cols: Int
        var rows: Int
    }

    var environment: [SSHEnvironmentVariable] = []
    var pty: PTY?
    /// `nil` requests the login shell.
    var command: String?
    /// Sent as the command's standard input once the requests are accepted, followed by
    /// EOF. `nil` leaves the input open and sends nothing (terminal sessions write later).
    var stdin: Data?
}

/// Where a session's output goes.
enum SessionSink: Sendable {
    /// Terminal output with backpressure. stderr (rare on a PTY) is merged into the stream.
    case stream(OutputBuffer)
    /// Collect stdout and stderr separately, each up to `limit` bytes; the rest is dropped.
    case collect(limit: Int)
    /// stdout as a stream with backpressure; of stderr only the last `stderrTail` bytes are
    /// kept (in ``SessionEnd/stderr``, with ``SessionEnd/truncated`` when more came).
    case streamStdout(OutputBuffer, stderrTail: Int)
}

/// How a session ended.
struct SessionEnd: Sendable {
    var exitStatus: Int?
    var exitSignal: String?
    var stdout = Data()
    var stderr = Data()
    var truncated = false
}

/// Completes the `ready` and `ended` promises of one session exactly once. Event loop only.
final class SessionControl {
    enum TimeoutScope {
        /// The timeout only limits the setup (channel open and requests).
        case setup
        /// The timeout limits the whole session (one-shot commands).
        case wholeSession
    }

    private var ready: EventLoopPromise<any Channel>?
    private var ended: EventLoopPromise<SessionEnd>?
    private let scope: TimeoutScope
    var timeout: Scheduled<Void>?
    var child: (any Channel)?
    private(set) var failed = false

    init(ready: EventLoopPromise<any Channel>, ended: EventLoopPromise<SessionEnd>, scope: TimeoutScope) {
        self.ready = ready
        self.ended = ended
        self.scope = scope
    }

    func becameReady(_ channel: any Channel) {
        if self.scope == .setup { self.timeout?.cancel() }
        self.ready?.succeed(channel)
        self.ready = nil
    }

    func finished(_ end: SessionEnd) {
        self.timeout?.cancel()
        self.ready?.fail(TransportError.channelClosed)
        self.ready = nil
        self.ended?.succeed(end)
        self.ended = nil
    }

    /// Fails whatever is still pending and closes the channel.
    func fail(_ error: TransportError) {
        guard self.ready != nil || self.ended != nil else { return }
        self.failed = true
        self.timeout?.cancel()
        self.ready?.fail(error)
        self.ready = nil
        self.ended?.fail(error)
        self.ended = nil
        self.child?.close(promise: nil)
    }
}

/// Runs one session channel: sends the start-up requests, hands output to the sink with
/// backpressure, records the exit status. Never logs payload bytes.
final class SessionHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let request: SessionRequest
    private let sink: SessionSink
    private let control: SessionControl
    /// Names of the requests whose reply is still outstanding, oldest first.
    private var awaitingReply: [String] = []
    private var started = false
    private var end = SessionEnd()
    private var limit = 0

    init(request: SessionRequest, sink: SessionSink, control: SessionControl) {
        self.request = request
        self.sink = sink
        self.control = control
        switch sink {
        case .collect(let limit), .streamStdout(_, let limit): self.limit = limit
        case .stream: break
        }
    }

    /// The buffer of the sinks that stream.
    private var streamBuffer: OutputBuffer? {
        switch self.sink {
        case .stream(let buffer), .streamStdout(let buffer, _): return buffer
        case .collect: return nil
        }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if let buffer = self.streamBuffer {
            let channel = context.channel
            buffer.setDemand { channel.read() }
        }
        if context.channel.isActive { self.start(context: context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        self.start(context: context)
        context.fireChannelActive()
    }

    private func start(context: ChannelHandlerContext) {
        guard !self.started else { return }
        self.started = true

        for variable in self.request.environment {
            let event = SSHChannelRequestEvent.EnvironmentRequest(
                wantReply: false,
                name: variable.name,
                value: variable.value
            )
            context.triggerUserOutboundEvent(event, promise: nil)
        }
        if let pty = self.request.pty {
            let event = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: pty.term,
                terminalCharacterWidth: pty.cols,
                terminalRowHeight: pty.rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                // IUTF8 (RFC 8160): the remote line discipline treats input as UTF-8.
                terminalModes: SSHTerminalModes([SSHTerminalModes.Opcode(rawValue: 42): 1])
            )
            self.awaitingReply.append("pty-req")
            context.triggerUserOutboundEvent(event, promise: nil)
        }
        if let command = self.request.command {
            self.awaitingReply.append("exec")
            context.triggerUserOutboundEvent(
                SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true),
                promise: nil
            )
        } else {
            self.awaitingReply.append("shell")
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        }
        context.read()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            if !self.awaitingReply.isEmpty {
                self.awaitingReply.removeFirst()
                if self.awaitingReply.isEmpty {
                    self.control.becameReady(context.channel)
                    self.sendInput(context: context)
                }
            }
        case is ChannelFailureEvent:
            if !self.awaitingReply.isEmpty {
                let name = self.awaitingReply.removeFirst()
                self.control.fail(.channelRequestRefused(request: name))
            }
        case let status as SSHChannelRequestEvent.ExitStatus:
            self.end.exitStatus = status.exitStatus
        case let signal as SSHChannelRequestEvent.ExitSignal:
            self.end.exitSignal = signal.signalName
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    /// Pieces of the standard input: well under the smallest maximum packet size a server
    /// may ask for (RFC 4254 §5.1 recommends accepting 32768 bytes).
    static let inputChunkBytes = 16 * 1024

    /// Writes ``SessionRequest/stdin`` and closes the output side (EOF). The channel queues
    /// what the peer's window has no room for yet, and the EOF behind it. Never logged.
    private func sendInput(context: ChannelHandlerContext) {
        guard let input = self.request.stdin else { return }
        var offset = input.startIndex
        while offset < input.endIndex {
            let end = min(offset + Self.inputChunkBytes, input.endIndex)
            var buffer = context.channel.allocator.buffer(capacity: end - offset)
            buffer.writeBytes(input[offset..<end])
            let message = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
            context.write(self.wrapOutboundOut(message), promise: nil)
            offset = end
        }
        context.flush()
        context.close(mode: .output, promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = self.unwrapInboundIn(data)
        guard case .byteBuffer(let bytes) = message.data else { return }
        switch self.sink {
        case .stream(let buffer):
            _ = buffer.append(bytes.readableBytesView)
        case .streamStdout(let buffer, _):
            if message.type == .stdErr {
                let dropped = Self.appendKeepingTail(bytes.readableBytesView, to: &self.end.stderr, limit: self.limit)
                self.end.truncated = dropped || self.end.truncated
            } else {
                _ = buffer.append(bytes.readableBytesView)
            }
        case .collect:
            if message.type == .stdErr {
                self.end.truncated = Self.append(bytes, to: &self.end.stderr, limit: self.limit) || self.end.truncated
            } else {
                self.end.truncated = Self.append(bytes, to: &self.end.stdout, limit: self.limit) || self.end.truncated
            }
        }
    }

    /// Returns `true` when bytes were dropped.
    private static func append(_ bytes: ByteBuffer, to data: inout Data, limit: Int) -> Bool {
        let room = max(0, limit - data.count)
        data.append(contentsOf: bytes.readableBytesView.prefix(room))
        return bytes.readableBytes > room
    }

    /// Appends `bytes` and keeps only the last `limit` bytes. Returns `true` when bytes
    /// were dropped.
    static func appendKeepingTail(_ bytes: some Collection<UInt8>, to data: inout Data, limit: Int) -> Bool {
        let total = data.count + bytes.count
        guard total > limit else {
            data.append(contentsOf: bytes)
            return false
        }
        var tail = Data(capacity: limit)
        tail.append(contentsOf: data.suffix(max(0, limit - bytes.count)))
        tail.append(contentsOf: bytes.suffix(limit))
        data = tail
        return true
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if let buffer = self.streamBuffer {
            // Backpressure: only ask for more while the consumer keeps up.
            if buffer.wantsMore { context.read() }
        } else {
            context.read()
        }
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.streamBuffer?.finish()
        self.control.finished(self.end)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let bytes = self.unwrapOutboundIn(data)
        let message = SSHChannelData(type: .channel, data: .byteBuffer(bytes))
        context.write(self.wrapOutboundOut(message), promise: promise)
    }
}
