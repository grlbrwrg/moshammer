import Foundation
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// A scripted `TerminalTransport`: tests push output and states, and read back
/// what was written, in order.
final class FakeTransport: TerminalTransport, LivenessProbing {
    enum Record: Equatable, Sendable {
        case write([UInt8])
        case resize(cols: Int, rows: Int)
    }

    struct Storage {
        var log: [Record] = []
        var connected = false
        var closed = false
        var connectCalls = 0
        var answersProbes = true
        var probeCalls = 0
    }

    let output: AsyncStream<Data>
    let state: AsyncStream<TransportState>
    private let outputContinuation: AsyncStream<Data>.Continuation
    private let stateContinuation: AsyncStream<TransportState>.Continuation
    private let gate: AsyncStream<Void>
    private let gateContinuation: AsyncStream<Void>.Continuation
    private let storage = Mutex(Storage())

    /// With `holdConnect`, `connect()` stops after `.connecting` until
    /// `finishConnect()` is called.
    let holdConnect: Bool
    /// Each write sleeps this long first, so out-of-order delivery would show.
    let writeDelay: Duration?
    let failure: TransportError?

    init(holdConnect: Bool = false, writeDelay: Duration? = nil, failure: TransportError? = nil) {
        self.holdConnect = holdConnect
        self.writeDelay = writeDelay
        self.failure = failure
        (output, outputContinuation) = AsyncStream.makeStream(of: Data.self)
        (state, stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
        (gate, gateContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    var log: [Record] { storage.withLock { $0.log } }
    var connectCalls: Int { storage.withLock { $0.connectCalls } }

    /// All written bytes, concatenated.
    var written: [UInt8] {
        log.reduce(into: []) { result, record in
            if case .write(let bytes) = record { result += bytes }
        }
    }

    var resizes: [Record] { log.filter { if case .resize = $0 { true } else { false } } }

    func connect() async throws {
        storage.withLock { $0.connectCalls += 1 }
        stateContinuation.yield(.connecting)
        if holdConnect {
            for await _ in gate { break }
        }
        if let failure {
            stateContinuation.yield(.failed(failure))
            stateContinuation.finish()
            outputContinuation.finish()
            throw failure
        }
        stateContinuation.yield(.authenticating)
        storage.withLock { $0.connected = true }
        stateContinuation.yield(.connected)
    }

    var probeCalls: Int { storage.withLock { $0.probeCalls } }
    var isClosed: Bool { storage.withLock { $0.closed } }

    /// Whether liveness probes are answered (a silently dead connection does not).
    func setAnswersProbes(_ answers: Bool) {
        storage.withLock { $0.answersProbes = answers }
    }

    func probeLiveness(timeout: Duration) async -> Bool {
        storage.withLock { storage in
            storage.probeCalls += 1
            return storage.connected && storage.answersProbes
        }
    }

    func finishConnect() {
        gateContinuation.yield()
    }

    func emit(_ text: String) {
        outputContinuation.yield(Data(text.utf8))
    }

    func drop(_ reason: DisconnectReason) {
        storage.withLock { $0.connected = false }
        stateContinuation.yield(.disconnected(reason))
        stateContinuation.finish()
        outputContinuation.finish()
    }

    func write(_ data: Data) async throws {
        guard storage.withLock({ $0.connected }) else { throw TransportError.notConnected }
        if let writeDelay { try? await Task.sleep(for: writeDelay) }
        storage.withLock { $0.log.append(.write(Array(data))) }
    }

    func resize(cols: Int, rows: Int) async throws {
        guard storage.withLock({ $0.connected }) else { throw TransportError.notConnected }
        storage.withLock { $0.log.append(.resize(cols: cols, rows: rows)) }
    }

    func close() async {
        let first = storage.withLock { storage -> Bool in
            if storage.closed { return false }
            storage.closed = true
            storage.connected = false
            return true
        }
        guard first else { return }
        stateContinuation.yield(.disconnected(.closedByUser))
        stateContinuation.finish()
        outputContinuation.finish()
    }
}

/// Thread-safe list, for callbacks.
final class Recorder<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    var values: [Value] { storage.withLock { $0 } }
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
}

struct TimedOut: Error {}

/// Polls until `condition` holds.
func eventually(
    timeout: Duration = .seconds(30), _ condition: @Sendable () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("condition not met within \(timeout)", sourceLocation: sourceLocation)
            throw TimedOut()
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

struct Harness {
    let engine: GhosttyTerminalEngine
    let transport: FakeTransport
    let pump: TerminalSessionPump
    let states = Recorder<ConnectionState>()
    let titles = Recorder<String>()
    let wakes = Recorder<Bool>()

    init(transport: FakeTransport = FakeTransport(), cols: Int = 80, rows: Int = 24) throws {
        engine = try GhosttyTerminalEngine(cols: cols, rows: rows)
        self.transport = transport
        let states = self.states
        let titles = self.titles
        let wakes = self.wakes
        pump = TerminalSessionPump(
            engine: engine, transport: transport, initialSize: TerminalSize(cols: cols, rows: rows),
            callbacks: .init(
                onState: { states.append($0) },
                onTitle: { titles.append($0) },
                onOutput: { wakes.append(true) }))
    }

    func connect() async throws {
        pump.start()
        let pump = self.pump
        try await eventually { pump.connectionState == .connected }
    }

    /// The text of viewport row `y`.
    func rowText(_ y: Int) throws -> String {
        let state = try engine.makeRenderState()
        state.update(honoringRenderHold: false)
        return state.rows()[y].text
    }
}
