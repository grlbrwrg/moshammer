import Foundation
import MoshKit
import Synchronization
import Transport

/// What `MoshSessionTransport` needs from one Mosh connection: `MoshTransport`, or a
/// scripted one in tests.
public protocol MoshLeg: TerminalTransport, AnyObject {
    var linkStatus: AsyncStream<MoshLinkStatus> { get }
    /// The precise reason behind a `.failed` or `.disconnected` state.
    var failure: MoshError? { get }
    /// The `mosh-server` process this leg started over SSH, when known.
    var serverProcessID: Int? { get }
    func timeSinceLastContact() async -> Duration?
    func rebind() async
    func snapshot() async -> MoshSessionSnapshot?
    /// Stops the leg without telling the server and returns a final snapshot.
    func detach() async -> MoshSessionSnapshot?
    /// Changes local echo prediction, also before `connect()` and while connected.
    func setPrediction(_ mode: MoshPrediction) async
}

extension MoshTransport: MoshLeg {}

/// The connections a Mosh session is made of. The app uses `live`; tests script them.
public struct MoshSessionLegs: Sendable {
    /// A new session: `mosh-server` over SSH, then UDP.
    public var bootstrap: @Sendable () -> any MoshLeg
    /// An existing session, from a stored snapshot.
    public var resume: @Sendable (MoshSessionSnapshot) -> any MoshLeg
    /// The plain connection used when Mosh cannot be (SSH with the same startup command);
    /// `nil` = never fall back.
    public var fallback: (@Sendable () -> any TerminalTransport)?
    /// Whether the host can be reached and signed in to at all (an SSH connection that is
    /// closed again); `nil` = yes. Asked when the resume of a session without a startup
    /// command got no answer.
    public var checkHost: @Sendable () async -> TransportError?

    public init(
        bootstrap: @escaping @Sendable () -> any MoshLeg,
        resume: @escaping @Sendable (MoshSessionSnapshot) -> any MoshLeg,
        fallback: (@Sendable () -> any TerminalTransport)?,
        checkHost: @escaping @Sendable () async -> TransportError?
    ) {
        self.bootstrap = bootstrap
        self.resume = resume
        self.fallback = fallback
        self.checkHost = checkHost
    }

    /// The real thing. `connection` (with the profile's authentication and password
    /// provider) and `hostKeyVerifier` are used for the bootstrap, the fallback and the
    /// host check alike, so the same host key and sign-in rules apply to all of them.
    public static func live(
        connection: SSHConnectionConfig, server: MoshServerConfig, terminal: SSHTerminalConfig,
        hostKeyVerifier: any HostKeyVerifier, options: MoshOptions = MoshOptions()
    ) -> MoshSessionLegs {
        let (cols, rows) = (terminal.cols, terminal.rows)
        return MoshSessionLegs(
            bootstrap: {
                MoshTransport(
                    ssh: connection, server: server, cols: cols, rows: rows, options: options,
                    hostKeyVerifier: hostKeyVerifier)
            },
            resume: { MoshTransport.resume(from: $0, cols: cols, rows: rows, options: options) },
            fallback: { SSHTransport(connection: connection, terminal: terminal, hostKeyVerifier: hostKeyVerifier) },
            checkHost: {
                var config = connection
                config.keepaliveInterval = nil
                do {
                    let probe = try await SSHConnection.connect(config, hostKeyVerifier: hostKeyVerifier)
                    await probe.close()
                    return nil
                } catch {
                    return (error as? TransportError) ?? .connectionLost(detail: nil)
                }
            })
    }
}

/// The transport of one attempt of a session whose profile says `transport = "mosh"`
/// (ADR 0011). One `connect()` does, in this order:
///
/// 1. **Resume**, when a snapshot is stored under the session's key and nobody else holds
///    it: `MoshTransport.resume`. The screen is repainted into the (fresh) engine.
///    When that fails see `MoshSessionPolicy.afterFailedResume`.
/// 2. **Bootstrap**: `mosh-server` over SSH, then UDP.
/// 3. **Fallback**: when the bootstrap failed for a reason that is Mosh's own (UDP does not
///    get through, `mosh-server` missing, no UTF-8 locale, …), the plain SSH connection
///    with the same startup command; `fallback` says why. A server that was started but
///    is unreachable is ended over that SSH connection. Authentication and host key
///    failures never fall back.
///
/// While it is connected over Mosh it keeps the stored snapshot fresh: once before
/// `.connected` is published (so a resumed session has a new one before anything is sent
/// with the new sequence numbers), then every few seconds when the state numbers or the
/// size changed, and on `prepareForSuspension()`. The snapshot is deleted when the session
/// is closed, the remote program ended or the server is gone; it stays when the transport
/// is merely dropped (the process dies), which is what a later resume needs.
///
/// `close()` ends the remote session, like `MoshTransport.close()`.
///
/// ## Cell widths
/// `mosh-server` keeps its own model of the screen and counts cells per code point: an
/// emoji ZWJ sequence is as wide as its parts, a variation selector changes nothing. Our
/// engine clusters graphemes (DEC mode 2027) and would put such a sequence into two cells,
/// so everything after it on the row would sit left of where the server addresses it. The
/// output of a Mosh leg therefore starts with "mode 2027 off" (`moshOutputPreamble`),
/// which makes the engine count like the server (checked against stock mosh-server 1.4 in
/// `MoshSessionInteropTests`; regional-indicator flags still differ). The SSH fallback
/// gets no preamble: there the remote programs talk to the engine directly.
///
/// Nothing is logged: no session key, no terminal bytes.
public final class MoshSessionTransport: ResumableTransport, LivenessProbing {
    public let output: AsyncStream<Data>
    public let state: AsyncStream<TransportState>
    public let linkEvents: AsyncStream<SessionLinkEvent>

    /// Fed to the terminal before the first output of a Mosh leg: grapheme clustering off.
    public static let moshOutputPreamble = Data("\u{1b}[?2027l".utf8)

    /// Bytes of output that may wait for the consumer before the forwarding tasks stop
    /// reading their legs.
    static let outputBacklogLimit = 1 << 20

    private enum Active {
        case none
        case mosh(any MoshLeg)
        case plain(any TerminalTransport)
    }

    /// The parts of a snapshot that are worth a write when they change (the sequence
    /// floor moves with every datagram and is safe to leave stale).
    private struct Marker: Equatable {
        var inputAckedState: UInt64
        var hostState: UInt64
        var cols: Int
        var rows: Int

        init(_ snapshot: MoshSessionSnapshot) {
            inputAckedState = snapshot.inputAckedState
            hostState = snapshot.hostState
            cols = snapshot.cols
            rows = snapshot.rows
        }
    }

    private struct State {
        var state = TransportState.idle
        /// The leg that is connecting or connected (what `close()` has to close).
        var current: (id: Int, leg: any TerminalTransport)?
        var active = Active.none
        var activeID: Int?
        var nextID = 0
        /// Terminal states of legs, by id.
        var ended: [Int: TransportState] = [:]
        var outputEnded: Set<Int> = []
        var outputFinished = false
        var closeRequested = false
        /// `detach()`: the remote session is meant to live on.
        var detachRequested = false
        var remoteEnd: RemoteSessionEnd?
        var fallback: TransportFallback?
        var continued = false
        var lease: MoshSnapshotStore.Lease?
        var lastSaved: Marker?
        var tasks: [Task<Void, Never>] = []
        /// Set by `setPrediction`: what every Mosh leg from now on is told.
        var prediction: MoshPrediction?
    }

    private let legs: MoshSessionLegs
    private let resumesRemoteSession: Bool
    private let snapshots: MoshSnapshotStore?
    private let snapshotKey: String?
    private let snapshotInterval: Duration
    private let storage = Mutex(State())
    /// The legs' output on its way to the consumer. Bounded: a forwarding task waits while
    /// `outputBacklogLimit` bytes are queued, so it stops reading its leg, and the leg holds
    /// back in turn (SSH: the channel's flow control; Mosh: `MoshOptions.outputBacklogLimit`).
    private let outputQueue: OutputQueue
    private let stateContinuation: AsyncStream<TransportState>.Continuation
    private let linkContinuation: AsyncStream<SessionLinkEvent>.Continuation

    /// - Parameters:
    ///   - resumesRemoteSession: the session has a startup command that picks up where it
    ///     left off (`zellij attach`), so a new Mosh session is as good as the old one.
    ///   - snapshots, snapshotKey: where the session's snapshot lives; without them the
    ///     session cannot be resumed by a later process.
    public init(
        legs: MoshSessionLegs, resumesRemoteSession: Bool, snapshots: MoshSnapshotStore? = nil,
        snapshotKey: String? = nil, snapshotInterval: Duration = .seconds(5)
    ) {
        self.legs = legs
        self.resumesRemoteSession = resumesRemoteSession
        self.snapshots = snapshotKey == nil ? nil : snapshots
        self.snapshotKey = snapshots == nil ? nil : snapshotKey
        self.snapshotInterval = snapshotInterval
        outputQueue = OutputQueue(highWatermark: Self.outputBacklogLimit)
        output = outputQueue.stream
        (state, stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
        (linkEvents, linkContinuation) = AsyncStream.makeStream(of: SessionLinkEvent.self)
    }

    deinit {
        let tasks = storage.withLock { $0.tasks }
        for task in tasks { task.cancel() }
        stateContinuation.finish()
        outputQueue.finish()
        linkContinuation.finish()
    }

    // MARK: State

    public var currentState: TransportState { storage.withLock { $0.state } }

    public var isRoaming: Bool {
        storage.withLock { state in
            if case .mosh = state.active, state.state == .connected { return true }
            return false
        }
    }

    public var continuedRemoteSession: Bool { storage.withLock { $0.continued } }
    public var remoteEnd: RemoteSessionEnd? { storage.withLock { $0.remoteEnd } }
    public var fallback: TransportFallback? { storage.withLock { $0.fallback } }

    /// Publishes a state change; terminal states are final. Returns whether it applied.
    @discardableResult
    private func transition(to next: TransportState, onlyFrom: TransportState? = nil) -> Bool {
        storage.withLock { state in
            guard !state.state.isTerminal, state.state != next else { return false }
            if let onlyFrom, state.state != onlyFrom { return false }
            state.state = next
            // Yielding under the lock keeps the published order equal to the transition order.
            stateContinuation.yield(next)
            if next.isTerminal {
                stateContinuation.finish()
                linkContinuation.finish()
                // The forwarding tasks end with their legs' streams; nothing is cancelled
                // here, so the last output still arrives.
                Self.finishOutputIfDone(&state, outputQueue)
            }
            return true
        }
    }

    /// The output ends with the state, but not before the active leg delivered its last
    /// bytes (the final screen of a program that exited).
    private static func finishOutputIfDone(_ state: inout State, _ output: OutputQueue) {
        guard state.state.isTerminal, !state.outputFinished else { return }
        if let active = state.activeID, !state.outputEnded.contains(active) { return }
        state.outputFinished = true
        output.finish()
    }

    // MARK: TerminalTransport

    public func connect() async throws {
        guard transition(to: .connecting, onlyFrom: .idle) else { throw TransportError.alreadyStarted }
        do {
            try await establish()
        } catch {
            let failure = (error as? TransportError) ?? .cancelled
            transition(to: .failed(failure))
            throw failure
        }
    }

    public func write(_ data: Data) async throws {
        guard let leg = connectedLeg else { throw TransportError.notConnected }
        try await leg.write(data)
    }

    public func resize(cols: Int, rows: Int) async throws {
        guard let leg = connectedLeg else { throw TransportError.notConnected }
        try await leg.resize(cols: cols, rows: rows)
    }

    public func close() async {
        let (leg, idle) = storage.withLock { state -> ((any TerminalTransport)?, Bool) in
            state.closeRequested = true
            return (state.current?.leg, state.state == .idle)
        }
        if idle {
            transition(to: .failed(.cancelled))
            return
        }
        await leg?.close()
    }

    /// Stops this transport and leaves the remote session running, with its snapshot stored
    /// for a later resume: what the death of the process does, done on purpose. The app
    /// has no use for it yet (closing a session ends it); the tests stand in for a process
    /// death with it. Not connected over Mosh: the same as `close()`.
    public func detach() async {
        let context = storage.withLock { state -> (leg: any MoshLeg, lease: MoshSnapshotStore.Lease?)? in
            guard case .mosh(let leg) = state.active, state.state == .connected else { return nil }
            state.closeRequested = true
            state.detachRequested = true
            return (leg, state.lease)
        }
        guard let context else {
            await close()
            return
        }
        // Stored before the lease is given up (when the leg's end is handled).
        if let lease = context.lease, let snapshots, let snapshot = await context.leg.snapshot() {
            await snapshots.save(snapshot, for: lease)
        }
        _ = await context.leg.detach()
    }

    /// Changes local echo prediction (the profile's `mosh.prediction`) for the Mosh leg
    /// that is connecting or connected, and for every later one of this transport. Guesses
    /// on screen are taken back at once when it is turned off. Nothing happens over SSH.
    public func setPrediction(_ mode: MoshPrediction) async {
        let leg = storage.withLock { state -> (any MoshLeg)? in
            state.prediction = mode
            return state.current?.leg as? any MoshLeg
        }
        await leg?.setPrediction(mode)
    }

    /// Tells a new leg the mode that was set after this transport was made, if any.
    private func applyPrediction(to leg: any MoshLeg) async {
        if let mode = storage.withLock({ $0.prediction }) { await leg.setPrediction(mode) }
    }

    private var connectedLeg: (any TerminalTransport)? {
        storage.withLock { $0.state == .connected ? $0.current?.leg : nil }
    }

    private var activeMoshLeg: (any MoshLeg)? {
        storage.withLock { state in
            if case .mosh(let leg) = state.active, state.state == .connected { return leg }
            return nil
        }
    }

    // MARK: ResumableTransport, LivenessProbing

    public func rebind() async {
        await activeMoshLeg?.rebind()
    }

    public func prepareForSuspension() async {
        _ = await persist(force: true)
    }

    /// Over Mosh there is nothing to probe (silence is not death; see `linkEvents`); the
    /// SSH fallback is probed like any SSH connection.
    public func probeLiveness(timeout: Duration) async -> Bool {
        let active = storage.withLock { $0.state == .connected ? $0.active : .none }
        switch active {
        case .none: return false
        case .mosh: return true
        case .plain(let leg): return await (leg as? any LivenessProbing)?.probeLiveness(timeout: timeout) ?? true
        }
    }

    // MARK: Connecting

    private func checkNotClosed() throws {
        if storage.withLock({ $0.closeRequested }) { throw TransportError.cancelled }
    }

    private func establish() async throws {
        let store = snapshots
        let key = snapshotKey
        // A snapshot whose session did not answer, kept until SSH shows the host is there.
        var doubtfulSnapshot = false

        if let store, let key, let claim = await store.claim(key) {
            ConnectTrace.shared.mark("snapshot read")
            let leg = legs.resume(claim.snapshot)
            await applyPrediction(to: leg)
            let (id, error) = await connectLeg(leg, preamble: Self.moshOutputPreamble)
            guard let error else {
                await adoptMosh(leg, id: id, lease: claim.lease, continued: true)
                return
            }
            ConnectTrace.shared.mark("resume failed")
            let moshError = leg.failure ?? .ssh(error)
            let closed = storage.withLock { $0.closeRequested }
            let action: MoshSessionPolicy.ResumeFailureAction =
                closed
                ? .stop : MoshSessionPolicy.afterFailedResume(moshError, resumesRemoteSession: resumesRemoteSession)
            switch action {
            case .stop:
                // Closed by the user while resuming: the session is not wanted any more.
                await store.release(claim.lease, delete: closed)
                throw TransportError.cancelled
            case .startNewSession(let snapshotIsDead):
                await store.release(claim.lease, delete: snapshotIsDead)
                doubtfulSnapshot = !snapshotIsDead
            case .reportSessionGone(let afterHostCheck):
                if afterHostCheck, let unreachable = await legs.checkHost() {
                    // The network or the sign-in is the problem: keep the snapshot.
                    await store.release(claim.lease, delete: false)
                    try checkNotClosed()
                    throw unreachable
                }
                await store.release(claim.lease, delete: true)
                try checkNotClosed()
                storage.withLock { $0.remoteEnd = .serverGone }
                throw TransportError.connectionLost(detail: "the Mosh session ended on the server")
            }
        }
        try checkNotClosed()

        ConnectTrace.shared.mark("new mosh session")
        let leg = legs.bootstrap()
        await applyPrediction(to: leg)
        let (id, error) = await connectLeg(leg, preamble: Self.moshOutputPreamble)
        guard let error else {
            let lease: MoshSnapshotStore.Lease? = if let store, let key { await store.takeOver(key) } else { nil }
            await adoptMosh(leg, id: id, lease: lease, continued: false)
            return
        }
        try checkNotClosed()
        let moshError = leg.failure ?? .ssh(error)
        guard let reason = MoshSessionPolicy.fallback(for: moshError), let makeFallback = legs.fallback else {
            throw error
        }
        // SSH got through, so the host is there and the old session (if any) is not.
        if doubtfulSnapshot, let store, let key { await store.discard(key) }

        let plain = makeFallback()
        storage.withLock { $0.fallback = reason }
        let (plainID, plainError) = await connectLeg(plain)
        if let plainError { throw plainError }
        adoptPlain(plain, id: plainID, strayServer: leg.serverProcessID)
    }

    /// Connects one leg, forwarding its output and its progress while it is the current one.
    ///
    /// - Parameter preamble: yielded before the leg's first output, if it ever has any.
    private func connectLeg(
        _ leg: any TerminalTransport, preamble: Data? = nil
    ) async -> (id: Int, error: TransportError?) {
        let id = storage.withLock { state -> Int? in
            guard !state.closeRequested else { return nil }
            state.nextID += 1
            state.current = (state.nextID, leg)
            return state.nextID
        }
        guard let id else { return (-1, .cancelled) }

        let output = outputQueue
        let forwardOutput = Task.detached { [weak self] in
            var preamble = preamble
            for await chunk in leg.output {
                if let first = preamble {
                    output.push(first)
                    preamble = nil
                }
                // Waits while the consumer is far behind (backpressure for the leg).
                await output.send(chunk)
            }
            self?.legOutputEnded(id)
        }
        let forwardState = Task.detached { [weak self] in
            for await next in leg.state { self?.legStateChanged(next, id: id) }
        }
        storage.withLock { $0.tasks += [forwardOutput, forwardState] }

        do {
            try await leg.connect()
            return (id, nil)
        } catch {
            return (id, (error as? TransportError) ?? .cancelled)
        }
    }

    private func legOutputEnded(_ id: Int) {
        storage.withLock { state in
            state.outputEnded.insert(id)
            Self.finishOutputIfDone(&state, outputQueue)
        }
    }

    private func legStateChanged(_ next: TransportState, id: Int) {
        switch next {
        case .idle, .connecting, .connected:
            // `.connected` is published when the leg was adopted.
            break
        case .authenticating:
            transition(to: .authenticating, onlyFrom: .connecting)
        case .disconnected, .failed:
            let isActive = storage.withLock { state -> Bool in
                state.ended[id] = next
                return state.activeID == id
            }
            if isActive { activeLegEnded(next) }
        }
    }

    private func adoptMosh(_ leg: any MoshLeg, id: Int, lease: MoshSnapshotStore.Lease?, continued: Bool) async {
        // First of all a fresh snapshot: a resumed session must not send much with its new
        // sequence numbers while only the old snapshot is stored.
        var marker: Marker?
        if let lease, let snapshots, let snapshot = await leg.snapshot(), await snapshots.save(snapshot, for: lease) {
            marker = Marker(snapshot)
        }
        let ended = storage.withLock { state -> TransportState? in
            state.active = .mosh(leg)
            state.activeID = id
            state.lease = lease
            state.continued = continued
            state.lastSaved = marker
            return state.ended[id]
        }

        let link = linkContinuation
        let forwardLink = Task.detached {
            for await status in leg.linkStatus {
                switch status {
                case .inContact:
                    link.yield(.inContact)
                case .noContact:
                    link.yield(.noContact(silence: await leg.timeSinceLastContact() ?? .zero))
                }
            }
        }
        var tasks = [forwardLink]
        if lease != nil {
            let interval = snapshotInterval
            tasks.append(
                Task.detached { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        guard await self.persist(force: false) else { return }
                    }
                })
        }
        storage.withLock { $0.tasks += tasks }

        transition(to: .connected)
        if let ended { activeLegEnded(ended) }
    }

    private func adoptPlain(_ leg: any TerminalTransport, id: Int, strayServer: Int?) {
        let ended = storage.withLock { state -> TransportState? in
            state.active = .plain(leg)
            state.activeID = id
            return state.ended[id]
        }
        transition(to: .connected)
        if let ended {
            activeLegEnded(ended)
            return
        }
        // The server we started is of no use; it would wait 60 s for a client.
        if let strayServer, let ssh = leg as? SSHTransport {
            Task.detached {
                _ = try? await ssh.exec(
                    MoshSessionPolicy.strayServerKillCommand(processID: strayServer),
                    options: SSHExecOptions(maxOutputBytes: 4096, timeout: .seconds(5)))
            }
        }
    }

    // MARK: The end

    private func activeLegEnded(_ end: TransportState) {
        let (active, lease, detached) = storage.withLock { ($0.active, $0.lease, $0.detachRequested) }
        guard case .mosh = active else {
            transition(to: end)
            return
        }
        if detached {
            // The remote session lives on, and so does its snapshot.
            if let lease, let snapshots {
                Task.detached { await snapshots.release(lease, delete: false) }
            }
            transition(to: end)
            return
        }
        let remoteEnd: RemoteSessionEnd?
        switch end {
        case .disconnected(.closedByUser): remoteEnd = nil
        case .disconnected(.remoteClosed): remoteEnd = .programEnded
        default: remoteEnd = .serverGone
        }
        storage.withLock { $0.remoteEnd = remoteEnd }
        // Closed, ended or gone: in each case nothing is left to resume.
        if let lease, let snapshots {
            Task.detached { await snapshots.release(lease, delete: true) }
        }
        transition(to: end)
    }

    // MARK: Snapshots

    /// Stores the current snapshot when it is worth it. `false` when the session is over.
    private func persist(force: Bool) async -> Bool {
        let context = storage.withLock { state -> (leg: any MoshLeg, lease: MoshSnapshotStore.Lease, last: Marker?)? in
            guard case .mosh(let leg) = state.active, state.state == .connected, let lease = state.lease else {
                return nil
            }
            return (leg, lease, state.lastSaved)
        }
        guard let context, let snapshots else { return false }
        guard let snapshot = await context.leg.snapshot() else { return true }
        let marker = Marker(snapshot)
        if !force, marker == context.last { return true }
        if await snapshots.save(snapshot, for: context.lease) {
            storage.withLock { $0.lastSaved = marker }
        }
        return true
    }

    /// Ends the server of a session that was closed while it had no connection (restored
    /// but not resumed yet), so its `mosh-server` does not wait forever: resume, shut down,
    /// forget the snapshot. Best effort; without a network only the snapshot is removed.
    public static func endStoredSession(
        key: String, store: MoshSnapshotStore,
        options: MoshOptions = MoshOptions(udpConnectTimeout: .seconds(5))
    ) async {
        guard let claim = await store.claim(key) else {
            await store.discard(key)
            return
        }
        let leg = MoshTransport.resume(
            from: claim.snapshot, cols: claim.snapshot.cols, rows: claim.snapshot.rows, options: options)
        if (try? await leg.connect()) != nil { await leg.close() }
        await store.release(claim.lease, delete: true)
    }
}
