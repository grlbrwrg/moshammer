import Foundation
import KeyStore
import MoshKit
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// A scripted Mosh connection for `MoshSessionTransport`.
final class FakeMoshLeg: MoshLeg {
    struct Storage {
        var connected = false
        var ended = false
        var closeCalls = 0
        var rebinds = 0
        var predictions: [MoshPrediction] = []
        var snapshotCalls = 0
        var hostState: UInt64 = 1
        var inputAckedState: UInt64 = 0
        var writes: [UInt8] = []
        var resizes: [TerminalSize] = []
        var failure: MoshError?
        var silence: Duration?
    }

    let output: AsyncStream<Data>
    let state: AsyncStream<TransportState>
    let linkStatus: AsyncStream<MoshLinkStatus>
    private let outputContinuation: AsyncStream<Data>.Continuation
    private let stateContinuation: AsyncStream<TransportState>.Continuation
    private let linkContinuation: AsyncStream<MoshLinkStatus>.Continuation
    private let storage = Mutex(Storage())

    /// What `connect()` fails with; `nil` = connects.
    let connectFailure: MoshError?
    /// Tells legs apart in stored snapshots.
    let port: Int
    let serverProcessID: Int?
    /// `connect()` waits for `release()`.
    private let gate: AsyncStream<Void>?
    private let gateContinuation: AsyncStream<Void>.Continuation?

    init(fails connectFailure: MoshError? = nil, port: Int = 60001, serverProcessID: Int? = nil, hold: Bool = false) {
        self.connectFailure = connectFailure
        self.port = port
        self.serverProcessID = serverProcessID
        (output, outputContinuation) = AsyncStream.makeStream(of: Data.self)
        (state, stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
        (linkStatus, linkContinuation) = AsyncStream.makeStream(of: MoshLinkStatus.self)
        if hold {
            let (gate, continuation) = AsyncStream.makeStream(of: Void.self)
            self.gate = gate
            gateContinuation = continuation
        } else {
            gate = nil
            gateContinuation = nil
        }
    }

    var failure: MoshError? { storage.withLock { $0.failure } }
    var rebinds: Int { storage.withLock { $0.rebinds } }
    var predictions: [MoshPrediction] { storage.withLock { $0.predictions } }
    var snapshotCalls: Int { storage.withLock { $0.snapshotCalls } }
    var closeCalls: Int { storage.withLock { $0.closeCalls } }
    var written: [UInt8] { storage.withLock { $0.writes } }
    var isConnected: Bool { storage.withLock { $0.connected } }

    func release() { gateContinuation?.yield() }

    func connect() async throws {
        stateContinuation.yield(.connecting)
        if let gate {
            for await _ in gate { break }
        }
        if storage.withLock({ $0.ended }) { throw TransportError.cancelled }
        if let connectFailure {
            storage.withLock {
                $0.failure = connectFailure
                $0.ended = true
            }
            stateContinuation.yield(.failed(connectFailure.transportError))
            finish()
            throw connectFailure.transportError
        }
        stateContinuation.yield(.authenticating)
        storage.withLock { $0.connected = true }
        linkContinuation.yield(.inContact)
        stateContinuation.yield(.connected)
    }

    func write(_ data: Data) async throws {
        guard isConnected else { throw TransportError.notConnected }
        storage.withLock { $0.writes += Array(data) }
    }

    func resize(cols: Int, rows: Int) async throws {
        guard isConnected else { throw TransportError.notConnected }
        storage.withLock { $0.resizes.append(TerminalSize(cols: cols, rows: rows)) }
    }

    func close() async {
        let wasConnected = storage.withLock { storage -> Bool? in
            storage.closeCalls += 1
            guard !storage.ended else { return nil }
            storage.ended = true
            defer { storage.connected = false }
            return storage.connected
        }
        guard let wasConnected else { return }
        stateContinuation.yield(wasConnected ? .disconnected(.closedByUser) : .failed(.cancelled))
        finish()
        gateContinuation?.yield()
    }

    func rebind() async {
        storage.withLock { $0.rebinds += 1 }
    }

    func setPrediction(_ mode: MoshPrediction) async {
        storage.withLock { $0.predictions.append(mode) }
    }

    func detach() async -> MoshSessionSnapshot? {
        let snapshot = await snapshot()
        let wasConnected = storage.withLock { storage -> Bool in
            defer {
                storage.connected = false
                storage.ended = true
            }
            return storage.connected
        }
        if wasConnected {
            stateContinuation.yield(.disconnected(.closedByUser))
            finish()
        }
        return snapshot
    }

    func timeSinceLastContact() async -> Duration? {
        storage.withLock { $0.silence }
    }

    func snapshot() async -> MoshSessionSnapshot? {
        storage.withLock { storage in
            guard storage.connected else { return nil }
            storage.snapshotCalls += 1
            return MoshSessionSnapshot(
                host: "192.0.2.1", port: port, key: Data(repeating: 7, count: 16),
                sequenceFloor: (1 << 40) + UInt64(storage.snapshotCalls), inputAckedState: storage.inputAckedState,
                hostState: storage.hostState, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0))
        }
    }

    // MARK: Script

    func emit(_ text: String) {
        outputContinuation.yield(Data(text.utf8))
    }

    /// The server sent a new screen state.
    func advance() {
        storage.withLock { $0.hostState += 1 }
    }

    func goSilent(for silence: Duration) {
        storage.withLock { $0.silence = silence }
        linkContinuation.yield(.noContact)
    }

    func hearAgain() {
        storage.withLock { $0.silence = .zero }
        linkContinuation.yield(.inContact)
    }

    /// The session ends by itself.
    func end(_ reason: DisconnectReason, failure: MoshError? = nil) {
        storage.withLock {
            $0.connected = false
            $0.ended = true
            $0.failure = failure
        }
        stateContinuation.yield(.disconnected(reason))
        finish()
    }

    func serverGone() {
        end(.connectionLost(detail: "the Mosh server is gone"), failure: .serverGone)
    }

    private func finish() {
        stateContinuation.finish()
        outputContinuation.finish()
        linkContinuation.finish()
    }
}

/// Hands out scripted legs to `MoshSessionTransport` and remembers them.
final class LegScript: Sendable {
    struct Storage {
        var bootstraps: [FakeMoshLeg] = []
        var resumes: [FakeMoshLeg] = []
        var resumedFrom: [MoshSessionSnapshot] = []
        var fallbacks: [FakeTransport] = []
        var hostChecks = 0
        /// Failures of the bootstraps to come, in order; beyond the list they connect.
        var bootstrapFailures: [MoshError?] = []
        var resumeFailures: [MoshError?] = []
        var fallbackFailure: TransportError?
        var hostUnreachable: TransportError?
        var allowsFallback = true
    }

    private let storage: Mutex<Storage>

    init(
        bootstrapFailures: [MoshError?] = [], resumeFailures: [MoshError?] = [], hostUnreachable: TransportError? = nil,
        allowsFallback: Bool = true, fallbackFailure: TransportError? = nil
    ) {
        storage = Mutex(
            Storage(
                bootstrapFailures: bootstrapFailures, resumeFailures: resumeFailures, fallbackFailure: fallbackFailure,
                hostUnreachable: hostUnreachable, allowsFallback: allowsFallback))
    }

    var bootstraps: [FakeMoshLeg] { storage.withLock { $0.bootstraps } }
    var resumes: [FakeMoshLeg] { storage.withLock { $0.resumes } }
    var resumedFrom: [MoshSessionSnapshot] { storage.withLock { $0.resumedFrom } }
    var fallbacks: [FakeTransport] { storage.withLock { $0.fallbacks } }
    var hostChecks: Int { storage.withLock { $0.hostChecks } }

    func failNextBootstraps(_ failures: [MoshError?]) {
        storage.withLock { $0.bootstrapFailures = failures }
    }

    private func makeBootstrap() -> FakeMoshLeg {
        storage.withLock { storage in
            let failure = storage.bootstrapFailures.isEmpty ? nil : storage.bootstrapFailures.removeFirst()
            let index = storage.bootstraps.count
            let leg = FakeMoshLeg(fails: failure, port: 61000 + index, serverProcessID: 4000 + index)
            storage.bootstraps.append(leg)
            return leg
        }
    }

    private func makeResume(_ snapshot: MoshSessionSnapshot) -> FakeMoshLeg {
        storage.withLock { storage in
            let failure = storage.resumeFailures.isEmpty ? nil : storage.resumeFailures.removeFirst()
            let leg = FakeMoshLeg(fails: failure, port: snapshot.port)
            storage.resumes.append(leg)
            storage.resumedFrom.append(snapshot)
            return leg
        }
    }

    private func makeFallback() -> FakeTransport {
        storage.withLock { storage in
            let transport = FakeTransport(failure: storage.fallbackFailure)
            storage.fallbacks.append(transport)
            return transport
        }
    }

    private func checkHost() -> TransportError? {
        storage.withLock { storage in
            storage.hostChecks += 1
            return storage.hostUnreachable
        }
    }

    var legs: MoshSessionLegs {
        let allowsFallback = storage.withLock { $0.allowsFallback }
        let fallback: @Sendable () -> any TerminalTransport = { [self] in makeFallback() }
        return MoshSessionLegs(
            bootstrap: { [self] in makeBootstrap() },
            resume: { [self] snapshot in makeResume(snapshot) },
            fallback: allowsFallback ? fallback : nil,
            checkHost: { [self] in checkHost() })
    }
}

/// Collects what a `MoshSessionTransport` publishes.
final class SessionTransportRecorder: Sendable {
    let states = Recorder<TransportState>()
    let links = Recorder<SessionLinkEvent>()
    private let chunks = Recorder<[UInt8]>()
    private let outputDone = Recorder<Bool>()

    init(_ transport: MoshSessionTransport) {
        let (states, links, chunks, outputDone) = (self.states, self.links, self.chunks, self.outputDone)
        let (stateStream, linkStream, outputStream) = (transport.state, transport.linkEvents, transport.output)
        Task { for await state in stateStream { states.append(state) } }
        Task { for await link in linkStream { links.append(link) } }
        Task {
            for await chunk in outputStream { chunks.append(Array(chunk)) }
            outputDone.append(true)
        }
    }

    var text: String { String(decoding: chunks.values.flatMap { $0 }, as: UTF8.self) }
    var outputFinished: Bool { !outputDone.values.isEmpty }
}

func makeSnapshotStore() -> MoshSnapshotStore {
    MoshSnapshotStore(storage: InMemorySecretStorage())
}

/// `eventually` for conditions that have to ask an actor.
func eventuallyAsync(
    timeout: Duration = .seconds(30), _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        if ContinuousClock.now > deadline {
            Issue.record("condition not met within \(timeout)", sourceLocation: sourceLocation)
            throw TimedOut()
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}
