import Foundation
import Synchronization
import Transport

/// Tunables of a Mosh session.
public struct MoshOptions: Sendable {
    /// How long ``MoshTransport/connect()`` waits for the first answer on the UDP port before
    /// it fails with ``MoshError/udpUnreachable(_:)``.
    public var udpConnectTimeout: Duration
    /// Silence from the server after which ``MoshLinkStatus/noContact`` is reported. The
    /// server sends at least every 3 s.
    public var noContactThreshold: Duration
    /// End the session after this much silence. `nil` (default) never gives up, like stock
    /// mosh: the session survives long outages and device sleep.
    public var silenceTimeout: Duration?
    /// How long ``MoshTransport/close()`` waits for the server to acknowledge the shutdown.
    public var shutdownTimeout: Duration
    /// Bytes of terminal output that may wait for the consumer of ``MoshTransport/output``.
    /// At this backlog the session stops taking datagrams until the consumer has caught up
    /// (the server repeats what was not acknowledged), so a consumer that stalls cannot make
    /// the output pile up without limit. Far above anything a screen update needs.
    public var outputBacklogLimit: Int
    /// Local echo prediction: typed characters are shown before the server confirms them
    /// (ADR 0020). ``MoshTransport/setPrediction(_:)`` changes it in a running session.
    public var prediction: MoshPrediction
    /// Tests only: the session's clock in milliseconds, instead of `ContinuousClock`. Lets
    /// a test jump over hours of "suspension".
    var clockForTesting: (@Sendable () -> UInt64)?
    /// Tests only: changes to the state machine's configuration.
    var coreConfigForTesting: (@Sendable (inout MoshCore.Config) -> Void)?

    public init(
        udpConnectTimeout: Duration = .seconds(8),
        noContactThreshold: Duration = .seconds(5),
        silenceTimeout: Duration? = nil,
        shutdownTimeout: Duration = .seconds(3),
        outputBacklogLimit: Int = 4 * 1024 * 1024,
        prediction: MoshPrediction = .adaptive
    ) {
        self.udpConnectTimeout = udpConnectTimeout
        self.noContactThreshold = noContactThreshold
        self.silenceTimeout = silenceTimeout
        self.shutdownTimeout = shutdownTimeout
        self.outputBacklogLimit = outputBacklogLimit
        self.prediction = prediction
    }
}

/// A byte budget for datagrams that were read from the socket and wait for the session.
///
/// The socket's callback runs on an event loop and hands datagrams to the session through
/// an unbounded stream. Anyone who can reach the UDP port can send datagrams (they are
/// only checked when the session decrypts them), so the bytes that wait are capped: a
/// datagram over the budget is dropped, which Mosh treats as packet loss.
final class InboundBudget: Sendable {
    private let used = Mutex(0)
    let limit: Int

    init(limit: Int = 4 * 1024 * 1024) {
        self.limit = limit
    }

    /// Takes `count` bytes of budget; `false` (and nothing taken) when that exceeds it.
    func reserve(_ count: Int) -> Bool {
        self.used.withLock { used in
            guard used + count <= self.limit else { return false }
            used += count
            return true
        }
    }

    func release(_ count: Int) {
        self.used.withLock { $0 = max(0, $0 - count) }
    }

    var bytesInUse: Int { self.used.withLock { $0 } }
}

/// Whether the server is currently heard. The transport stays `.connected` in both cases:
/// Mosh sessions survive outages.
public enum MoshLinkStatus: Sendable, Equatable {
    /// Datagrams from the server arrive.
    case inContact
    /// Connected, but nothing was heard for ``MoshOptions/noContactThreshold``. The UI should
    /// say so (stock mosh shows "Last contact N seconds ago").
    case noContact
}

extension Duration {
    var milliseconds: UInt64 {
        let (seconds, attoseconds) = self.components
        guard seconds >= 0 else { return 0 }
        return UInt64(seconds) * 1000 + UInt64(max(0, attoseconds) / 1_000_000_000_000_000)
    }
}

/// The newest host state and what belongs to it. Internal: nothing outside MoshKit reads
/// screens yet.
struct MoshScreenStatus: Sendable {
    /// The number of the host state the terminal shows.
    var hostState: UInt64
    /// Our copy of that state; `nil` while the model is off (see ``HostScreen``).
    var screen: HostScreen?
    /// What the terminal shows: `screen` with the visible guesses of local echo
    /// prediction over it (ADR 0020).
    var displayed: HostScreen?
    /// The newest input state whose keystrokes the remote program had seen when the server
    /// made `hostState`.
    var echoAcknowledged: UInt64?
    /// The newest input state the server holds.
    var inputAcknowledged: UInt64
    /// The number a keystroke typed now will be sent under.
    var upcomingInputState: UInt64
    /// Milliseconds; `nil` before the first sample and after a wake-up.
    var smoothedRoundTrip: Double?
    var heldScreens: Int
}

/// The thin asynchronous driver around ``MoshCore``: it owns the UDP socket and the timer and
/// forwards everything else to the state machine.
actor MoshSession {
    enum End: Sendable, Equatable {
        case closedByUser
        case remoteClosed
        case failed(MoshError)
        /// Stopped locally without telling the server (``MoshTransport/detach()``).
        case detached
    }

    struct Sinks: Sendable {
        var output: @Sendable (Data) -> Void
        /// The consumer of `output` is far behind. While this is `true` a connected session
        /// drops incoming datagrams unread, exactly as if the network had lost them: the
        /// server's state is not acknowledged, so it sends the newest screen again later,
        /// and nothing piles up here. Mosh has no other way to slow a server down.
        var outputCongested: @Sendable () -> Bool = { false }
        var linkStatus: @Sendable (MoshLinkStatus) -> Void
        /// Called exactly once, when the session is over.
        var ended: @Sendable (End) -> Void
    }

    private enum Inbound: Sendable {
        case link(generation: Int, UDPLinkEvent)
        case sendFailed(generation: Int)
    }

    private var core: MoshCore
    private let host: String
    private let port: Int
    private let key: [UInt8]
    private let options: MoshOptions
    private let sinks: Sinks
    /// Milliseconds on a clock that keeps counting while the process is suspended
    /// (`ContinuousClock`): a suspension then shows as a jump, which the core takes for
    /// what it is (`MoshCore.isPause`). With a clock that stops instead, the timers would
    /// carry on where they were (the next heartbeat seconds away) and nobody would know
    /// that the socket and the round-trip estimate are stale.
    private let clock: @Sendable () -> UInt64

    private var link: UDPLink?
    /// The socket whose events count: `link`'s.
    private var generation = 0
    private var nextGeneration = 0
    private let inbound: AsyncStream<Inbound>
    private let inboundContinuation: AsyncStream<Inbound>.Continuation
    private let inboundBudget = InboundBudget()
    private var pumpTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var scheduledWakeup: UInt64?

    private var connected = false
    private var connectDeadline: UInt64?
    private var connectWaiters: [CheckedContinuation<Void, any Error>] = []
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var end: End?
    /// After the server's shutdown: keep answering its retransmissions until this time.
    private var lingerUntil: UInt64?

    private var firstRefusalAt: UInt64?
    private var refusals = 0
    private var lastAutomaticRebindAt: UInt64?
    private var rebinding = false
    /// The first output was noted in `ConnectTrace`.
    private var tracedOutput = false

    /// `host` must be an IP literal.
    init(
        makeCore: (UInt64) throws -> MoshCore,
        host: String,
        port: Int,
        key: [UInt8],
        options: MoshOptions,
        sinks: Sinks
    ) throws {
        if let clock = options.clockForTesting {
            self.clock = clock
        } else {
            let epoch = ContinuousClock.now
            self.clock = { (ContinuousClock.now - epoch).milliseconds }
        }
        self.core = try makeCore(self.clock())
        self.host = host
        self.port = port
        self.key = key
        self.options = options
        self.sinks = sinks
        (self.inbound, self.inboundContinuation) = AsyncStream.makeStream(of: Inbound.self)
    }

    private var now: UInt64 { self.clock() }

    /// The current time, for an entry point that is about to hand it to the core. When
    /// the process was suspended since the core's last tick (rule T-11), what this driver
    /// keeps on the same clock is put right first, so that nothing counts the time spent
    /// suspended:
    /// - ICMP refusals from before prove nothing about now (rule P-6 wants them to repeat
    ///   over a second *of running time*);
    /// - a connect that was cut off gets its full time again, instead of failing the
    ///   moment the process runs (and sending the session to the SSH fallback);
    /// - the core restarts its silence, forgets its timing and sends a wake probe;
    /// - the socket is replaced: iOS may have reclaimed it, and its port mapping in a NAT
    ///   on the way is probably gone.
    private func enter() -> UInt64 {
        let now = self.now
        guard self.end == nil, self.core.isPause(now: now) else { return now }
        self.firstRefusalAt = nil
        self.refusals = 0
        self.lastAutomaticRebindAt = nil
        if !self.connected, self.connectDeadline != nil {
            self.connectDeadline = now + self.options.udpConnectTimeout.milliseconds
        }
        self.core.resumedAfterPause(now: now)
        self.pausesHandled += 1
        Task { [weak self] in await self?.rebind() }
        return now
    }

    /// For tests: how often a suspension was noticed and handled.
    private(set) var pausesHandled = 0
    /// For tests and benchmarks: the state machine's counters.
    var statistics: MoshCore.Statistics { self.core.statistics }
    /// The newest host state as the session knows it (ADR 0019): what local echo
    /// prediction will work from (`docs/mosh.md`, "Prediction: design notes"). Tests use it
    /// to compare our copy of the screen with what the terminal was fed.
    var screenStatus: MoshScreenStatus {
        MoshScreenStatus(
            hostState: self.core.hostState, screen: self.core.confirmedScreen, displayed: self.core.displayedScreen,
            echoAcknowledged: self.core.echoAcknowledged, inputAcknowledged: self.core.inputAcked,
            upcomingInputState: self.core.upcomingInputState, smoothedRoundTrip: self.core.rtt.srtt,
            heldScreens: self.core.heldScreenCount)
    }

    // MARK: Lifecycle

    /// Opens the socket, sends the first datagram and waits for the first authentic answer.
    func start() async throws {
        do {
            try await self.openLink()
        } catch {
            let failure = MoshError.socketFailure(detail: "cannot open a UDP socket")
            self.finish(.failed(failure))
            throw failure
        }
        ConnectTrace.shared.mark("mosh socket open")
        let stream = self.inbound
        self.pumpTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event)
            }
        }
        self.connectDeadline = self.now + self.options.udpConnectTimeout.milliseconds
        self.core.tick(now: self.now)
        self.pump()
        if self.connected { return }
        if let end = self.end { throw Self.error(for: end) }
        try await withCheckedThrowingContinuation { continuation in
            self.connectWaiters.append(continuation)
        }
    }

    private static func error(for end: End) -> MoshError {
        if case .failed(let error) = end { return error }
        return .ssh(.cancelled)
    }

    /// Opens a new socket and makes it the current one. The old one keeps receiving until
    /// then: an answer that is on its way to the old port is still taken.
    private func openLink() async throws {
        self.nextGeneration += 1
        let generation = self.nextGeneration
        let continuation = self.inboundContinuation
        let budget = self.inboundBudget
        let link: UDPLink
        do {
            link = try await UDPLink.open(host: self.host, port: self.port) { event in
                // Bounded: a flood of datagrams is dropped here instead of queueing up.
                if case .datagram(let bytes) = event, !budget.reserve(bytes.count) { return }
                continuation.yield(.link(generation: generation, event))
            }
        } catch {
            // No socket to be had (no network at all): the old one is of no use either.
            if generation > self.generation {
                self.generation = generation
                self.link?.close()
                self.link = nil
            }
            throw error
        }
        guard self.end == nil, generation > self.generation else {
            link.close()
            return
        }
        self.generation = generation
        self.link?.close()
        self.link = link
    }

    // MARK: API

    func write(_ bytes: [UInt8]) -> Bool {
        guard self.end == nil else { return false }
        // While the consumer of the output is far behind, guesses would only add to what
        // waits for it (and be stale when it gets there).
        let accepted = self.core.userInput(bytes, now: self.enter(), predict: !self.sinks.outputCongested())
        self.pump()
        return accepted
    }

    func setPrediction(_ mode: MoshPrediction) {
        guard self.end == nil else { return }
        self.core.setPrediction(mode, now: self.enter())
        self.pump()
    }

    func resize(cols: Int, rows: Int) {
        guard self.end == nil else { return }
        self.core.resize(cols: cols, rows: rows, now: self.enter())
        self.pump()
    }

    /// Replaces the UDP socket (new local port, current local address) and sends at once
    /// from the new one, something the server answers at once (the core's wake probe):
    /// after a network change, and after the process was suspended. Cheap (one socket),
    /// and nothing is lost that the protocol does not repeat.
    func rebind() async {
        // One that is under way sends when its socket is there, which is as good.
        guard self.end == nil, !self.rebinding else { return }
        self.rebinding = true
        defer { self.rebinding = false }
        ConnectTrace.shared.mark("mosh rebind")
        // Called after a suspension before the timer noticed it: the wake probe also
        // leaves through the old socket, in case that one still works.
        _ = self.enter()
        self.pump()
        self.firstRefusalAt = nil
        self.refusals = 0
        // If the network is down right now, the next automatic attempt follows a send failure.
        try? await self.openLink()
        guard self.end == nil else { return }
        self.core.networkChanged(now: self.now)
        self.pump()
    }

    func snapshot() -> MoshSessionSnapshot? {
        guard self.connected, self.end == nil else { return nil }
        return self.core.snapshot(host: self.host, port: self.port, key: self.key, createdAt: Date())
    }

    /// Shutdown handshake; returns when the server acknowledged or the timeout passed.
    func close() async {
        guard self.end == nil else { return }
        self.core.beginShutdown(now: self.enter())
        self.pump()
        guard self.end == nil else { return }
        await withCheckedContinuation { continuation in
            self.closeWaiters.append(continuation)
        }
    }

    /// Stops without telling the server, so the session can be resumed from a snapshot.
    func detach() -> MoshSessionSnapshot? {
        let snapshot = self.snapshot()
        self.finish(.detached)
        return snapshot
    }

    /// Time since the server was last heard, not counting time the process was suspended.
    func silence() -> Duration {
        let now = self.enter()
        self.pump()
        return .milliseconds(Int64(self.core.silence(now: now)))
    }

    // MARK: Events

    private func handle(_ event: Inbound) async {
        switch event {
        case .link(let generation, let linkEvent):
            if case .datagram(let bytes) = linkEvent { self.inboundBudget.release(bytes.count) }
            guard generation == self.generation else { return }
            switch linkEvent {
            case .datagram(let bytes):
                if self.connected, self.sinks.outputCongested() { return }
                let before = self.core.statistics.datagramsReceived
                self.core.receive(bytes, now: self.enter())
                if self.core.statistics.datagramsReceived != before {
                    self.firstRefusalAt = nil
                    self.refusals = 0
                }
                self.pump()
            case .refused:
                self.noteRefusal()
            case .failed, .closed:
                await self.automaticRebind()
            }
        case .sendFailed(let generation):
            guard generation == self.generation else { return }
            ConnectTrace.shared.mark("mosh send failed")
            await self.automaticRebind()
        }
    }

    /// ICMP port unreachable. One is not proof (it can be forged by an off-path attacker who
    /// guesses the ports, or be a leftover): act when it repeats over at least a second
    /// while nothing authentic arrives.
    private func noteRefusal() {
        guard self.end == nil, self.lingerUntil == nil else { return }
        let now = self.enter()
        self.refusals += 1
        let first = self.firstRefusalAt ?? now
        self.firstRefusalAt = first
        if self.refusals >= 2, now - first >= 1000 {
            self.finish(.failed(self.connected ? .serverGone : .udpUnreachable(.portUnreachable)))
        }
    }

    /// The socket broke, usually because the local address went away. Try a fresh one, at
    /// most once per second.
    private func automaticRebind() async {
        guard self.end == nil else { return }
        let now = self.now
        if let last = self.lastAutomaticRebindAt, now - last < 1000 { return }
        self.lastAutomaticRebindAt = now
        await self.rebind()
    }

    private func timerFired() {
        self.scheduledWakeup = nil
        guard self.end == nil else { return }
        let now = self.enter()
        if let linger = self.lingerUntil, now >= linger {
            self.finish(.remoteClosed)
            return
        }
        if !self.connected, let deadline = self.connectDeadline, now >= deadline {
            let seconds = Int(self.options.udpConnectTimeout.milliseconds / 1000)
            self.finish(.failed(.udpUnreachable(.noResponse(afterSeconds: seconds))))
            return
        }
        if self.connected, let limit = self.options.silenceTimeout, self.core.silence(now: now) >= limit.milliseconds {
            self.finish(.failed(.silenceTimeout))
            return
        }
        self.core.tick(now: now)
        self.pump()
    }

    /// Carries out what the core produced and schedules the next tick.
    private func pump() {
        let output = self.core.drain()
        if let link = self.link {
            let generation = self.generation
            let continuation = self.inboundContinuation
            for datagram in output.datagrams {
                if !self.connected { ConnectTrace.shared.mark("mosh datagram sent") }
                link.send(datagram) { continuation.yield(.sendFailed(generation: generation)) }
            }
        } else if !output.datagrams.isEmpty, !self.rebinding, self.end == nil {
            // No socket (the last attempt to open one failed, for example without any
            // network): the datagrams are lost like any others, and we try again. The core
            // keeps sending at least every heartbeat interval, so this repeats until it works.
            Task { [weak self] in await self?.automaticRebind() }
        }
        if !output.hostBytes.isEmpty {
            if !self.tracedOutput {
                self.tracedOutput = true
                ConnectTrace.shared.mark("mosh first screen")
            }
            self.sinks.output(Data(output.hostBytes))
        }
        for event in output.events {
            switch event {
            case .connected:
                ConnectTrace.shared.mark("mosh server heard")
                self.connected = true
                self.connectDeadline = nil
                let waiters = self.connectWaiters
                self.connectWaiters = []
                for waiter in waiters { waiter.resume() }
                self.sinks.linkStatus(.inContact)
            case .contactLost:
                self.sinks.linkStatus(.noContact)
            case .contactRestored:
                self.sinks.linkStatus(.inContact)
            case .remoteClosed:
                // Keep answering retransmitted shutdowns for a moment, then end.
                if self.lingerUntil == nil { self.lingerUntil = self.now + 600 }
            case .closed:
                self.finish(.closedByUser)
            case .failed(let failure):
                self.finish(.failed(failure == .sequenceExhausted ? .sequenceExhausted : .invalidSnapshot))
            }
        }
        self.scheduleTimer()
    }

    private func scheduleTimer() {
        guard self.end == nil else { return }
        let now = self.now
        var wakeup = self.core.nextWakeup(now: now) ?? (now + 1000)
        if let deadline = self.connectDeadline, !self.connected { wakeup = min(wakeup, deadline) }
        if let linger = self.lingerUntil { wakeup = min(wakeup, linger) }
        if self.connected, let limit = self.options.silenceTimeout {
            let silence = self.core.silence(now: now)
            wakeup = min(wakeup, now + (limit.milliseconds > silence ? limit.milliseconds - silence : 1))
        }
        wakeup = max(wakeup, now + 1)
        if let scheduled = self.scheduledWakeup, scheduled <= wakeup, scheduled > now { return }
        self.scheduledWakeup = wakeup
        self.timerTask?.cancel()
        let delay = Duration.milliseconds(Int64(wakeup - now))
        self.timerTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.timerFired()
        }
    }

    private func finish(_ end: End) {
        guard self.end == nil else { return }
        self.end = end
        self.timerTask?.cancel()
        self.timerTask = nil
        self.link?.close()
        self.link = nil
        self.inboundContinuation.finish()
        let connectWaiters = self.connectWaiters
        self.connectWaiters = []
        for waiter in connectWaiters { waiter.resume(throwing: Self.error(for: end)) }
        let closeWaiters = self.closeWaiters
        self.closeWaiters = []
        for waiter in closeWaiters { waiter.resume() }
        self.sinks.ended(end)
    }
}
