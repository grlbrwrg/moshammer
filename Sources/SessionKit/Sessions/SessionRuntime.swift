import Synchronization
import TerminalCore
import Transport

/// The objects of one connection attempt: a fresh engine, and the pump that connects it to
/// a fresh transport.
public struct SessionConnection: Sendable {
    public let engine: GhosttyTerminalEngine
    public let pump: TerminalSessionPump
    /// The pump's transport, when its remote session survives without the client (Mosh).
    /// The runtime then roams instead of reconnecting; see `ResumeStrategy.resumeInPlace`.
    public let resumable: (any ResumableTransport)?

    public init(engine: GhosttyTerminalEngine, pump: TerminalSessionPump, resumable: (any ResumableTransport)? = nil) {
        self.engine = engine
        self.pump = pump
        self.resumable = resumable
    }
}

/// Builds the engine, transport and pump of one attempt. The app's implementation resolves
/// the profile's key, builds the transport for the profile's transport kind and shows
/// prompts when `mode` allows them; tests use a scripted transport.
///
/// This is the extension point for other transports (Mosh, M6): the factory decides which
/// `TerminalTransport` a session gets, and `resumeStrategy` says what coming back means.
public struct SessionConnectionFactory: Sendable {
    public typealias Make =
        @Sendable (
            _ mode: ReconnectMachine.ConnectMode, _ size: TerminalSize, _ callbacks: TerminalSessionPump.Callbacks
        ) async -> Result<SessionConnection, TransportError>

    public var resumeStrategy: ResumeStrategy
    /// Must create the pump with the given callbacks and must not start it.
    public var make: Make

    public init(resumeStrategy: ResumeStrategy = .reconnect, make: @escaping Make) {
        self.resumeStrategy = resumeStrategy
        self.make = make
    }
}

/// One session's connection life, without UI: owns the `ReconnectMachine`, performs its
/// effects (builds connections through the factory, runs the backoff timer and liveness
/// probes) and keeps the connection whose screen is shown.
///
/// ## What is shown
/// `snapshot.live` is the connection the terminal displays. During a reconnect it stays
/// the *old* one (its transport closed, its engine still holding the last screen, which the
/// UI dims) until the new attempt reaches `.connected` and, for a transport that starts a
/// new remote program (SSH), its program painted its first screen (output, then
/// `firstFrameQuiet` without any, at most `firstFrameLimit`); then the new connection, with
/// its fresh engine, replaces it. So a reconnect never feeds a new program's output into an
/// engine with stale modes, a failed attempt changes nothing on screen, and there is no
/// blank screen between the old picture and Zellij's repaint.
///
/// ## Waking up (SSH; `ResumeStrategy.reconnect`)
/// When the app comes back (`foregrounded`) or the network changes, a connected session's
/// connection may be dead without anybody having noticed. It is probed, and a new
/// connection is prepared on speculation (`ReconnectMachine.Effect.preconnect`): at once
/// after a long pause, after `ReconnectPolicy.preconnectDelay` otherwise. The speculative
/// connection only connects and signs in (`TerminalSessionPump.prepare`, no pty, no
/// startup command), so if the probe answers first it is closed and nothing ran on the
/// server. If it is signed in first, or the probe fails, it becomes the reconnect attempt
/// and its session is started. Meanwhile:
/// - `snapshot.wakingSince` says since when this is going on; the UI shows nothing for
///   `SessionWake.grace`, then "Reconnecting…".
/// - Keys typed into the old connection are held (`TerminalSessionPump.holdInput`). If the
///   old connection answers they are written to it. If it was dead, the keys typed within
///   the grace go to the new connection once its startup command shows its first screen,
///   when the session has a startup command that resumes (Zellij), they are at most
///   `heldInputMaxBytes` and the first of them is at most `heldInputMaxAge` old. A fresh
///   plain shell never gets them.
/// - With a `ReconnectScheduler`, new connections wait for a slot; the session on screen
///   (`foregrounded(priority: true)`) goes first.
///
/// ## Sessions that survive without us (`ResumeStrategy.resumeInPlace`, Mosh)
/// A connection with a `resumable` transport that is roaming is never torn down because
/// the app was away or the network changed. Where an SSH connection is probed (return to
/// the foreground, a usable path after a change), it is told to `rebind()` and the
/// protocol picks up by itself; before a suspension it stores what a later process needs
/// (`prepareForSuspension()`). Whether the server is heard is part of the snapshot
/// (`link`), not a phase: the session stays `connected`, keystrokes keep flowing into the
/// transport's queue, and the chip says "No contact for 12 s…". When the transport says
/// that the remote session itself is over (`remoteEnd`), the machine decides: a session
/// with a startup command starts a new one with the usual backoff, a plain shell ends
/// ("Session ended on the server"). The same transport may instead have fallen back to a
/// plain connection (`fallback`); that one is probed and reconnected like SSH (without a
/// speculative connection).
///
/// ## Threads
/// Every method may be called from any thread. Events are delivered on background tasks;
/// `onChange` carries no payload: read `snapshot` (on the main thread, hop first).
public final class SessionRuntime: Sendable {
    public struct Snapshot: Sendable {
        public var phase: SessionPhase
        public var notice: ReconnectMachine.Notice?
        /// The connection on screen; `nil` before the first attempt has a pump.
        public var live: SessionConnection?
        /// `live` is the connection of the current attempt (not a dead one kept for its
        /// last screen).
        public var liveIsCurrent: Bool
        /// The transport state of the current attempt, for "Connecting…" vs
        /// "Authenticating…" and for the host key mismatch details.
        public var transportState: ConnectionState
        /// The mode of the current or last attempt.
        public var mode: ReconnectMachine.ConnectMode
        /// The link of a roaming session (Mosh) that is connected; `nil` for every other
        /// connection and phase.
        public var link: SessionLinkState?
        /// The current connection is the plain fallback of a roaming transport, and why.
        public var fallback: TransportFallback?
        /// The first attempt of a session that is brought back after the app was ended,
        /// with a transport that continues its remote session (Mosh), is running since
        /// then: the chip says "Resuming…" rather than "Reconnecting…" for a moment.
        public var resumingSince: ContinuousClock.Instant?
        /// The connection is being checked, and replaced if it is dead, since then (the app
        /// came back, or the network changed); `nil` otherwise. See `SessionWake`.
        public var wakingSince: ContinuousClock.Instant?
    }

    public struct Events: Sendable {
        /// The snapshot changed.
        public var onChange: @Sendable () -> Void
        /// From the current connection only.
        public var onTitle: @Sendable (String) -> Void
        public var onOutput: @Sendable () -> Void
        public var onBell: @Sendable () -> Void
        public var onClipboardWrite: @Sendable (TerminalClipboardWrite) -> Void

        public init(
            onChange: @escaping @Sendable () -> Void = {},
            onTitle: @escaping @Sendable (String) -> Void = { _ in },
            onOutput: @escaping @Sendable () -> Void = {},
            onBell: @escaping @Sendable () -> Void = {},
            onClipboardWrite: @escaping @Sendable (TerminalClipboardWrite) -> Void = { _ in }
        ) {
            self.onChange = onChange
            self.onTitle = onTitle
            self.onOutput = onOutput
            self.onBell = onBell
            self.onClipboardWrite = onClipboardWrite
        }
    }

    /// Keys typed during a wake-up are replayed into the replacement connection only up to
    /// this many bytes (more is a paste or a command typed blind: dropped as a whole).
    public static let heldInputMaxBytes = 64
    /// …and only if the first of them was typed at most this long ago.
    public static let heldInputMaxAge = Duration.seconds(2)
    /// The first screen of a new connection's program is complete when no output came for
    /// this long after the first. Zellij sends its repaint in one burst (measured: all of it
    /// within 2–15 ms of the first byte, also at 120 ms round trip).
    public static let firstFrameQuiet = Duration.milliseconds(40)
    /// The old screen stays at most this long after the new connection is up.
    public static let firstFrameLimit = Duration.milliseconds(1500)

    /// The generation of one attempt, known only once the attempt is current. A speculative
    /// connection gets its generation when a reconnect takes it over.
    private final class AttemptToken: Sendable {
        let generation: Mutex<Int?>

        init(generation: Int?) {
            self.generation = Mutex(generation)
        }

        var value: Int? { generation.withLock { $0 } }
    }

    /// A new connection prepared while the old one is probed.
    private struct Speculation {
        let id: Int
        let token: AttemptToken
        var connection: SessionConnection?
        /// Signed in (`prepare` succeeded).
        var ready = false
        /// Taken over as the current attempt (its token has the generation).
        var adopted = false
        var task: Task<Void, Never>?
    }

    private enum Slot {
        case none, waiting, held
    }

    private struct State {
        var machine: ReconnectMachine
        var live: SessionConnection?
        /// The generation `live` was built in.
        var liveGeneration = 0
        /// The attempt in progress, until it is connected (then it becomes `live`) and,
        /// for SSH, has shown its first screen.
        var candidate: SessionConnection?
        /// Bumped whenever the current transport is replaced or dropped; callbacks of
        /// older generations are ignored.
        var generation = 0
        var transportState = ConnectionState.idle
        var mode = ReconnectMachine.ConnectMode.initial
        var size: TerminalSize
        var timer: Task<Void, Never>?
        var attemptTask: Task<Void, Never>?
        /// Since when the current roaming connection has not heard its server.
        var silentSince: ContinuousClock.Instant?
        var fallback: TransportFallback?
        var networkSatisfied = true
        var suspended = false
        /// The app's last return to the foreground: silence is counted from there, so the
        /// time spent suspended does not show as "No contact for 10 min".
        var resumedAt: ContinuousClock.Instant?
        /// Since when the system has no usable network path.
        var offlineSince: ContinuousClock.Instant?
        /// When the first attempt of a restored resume-in-place session began.
        var resumingSince: ContinuousClock.Instant?

        // Waking up (SSH).
        var backgroundedAt: ContinuousClock.Instant?
        var wakingSince: ContinuousClock.Instant?
        /// Bumped on every return to the foreground: a probe that was running across a
        /// suspension measured the suspension, not the connection.
        var wakeEpoch = 0
        /// A probe of the live connection is running.
        var probing = false
        var speculation: Speculation?
        var nextSpeculationID = 0
        /// The candidate is connected; the old screen stays until its first frame.
        var frameTask: Task<Void, Never>?
        var slot = Slot.none
        /// This session is the one on screen in the current wake-up (scheduler priority).
        var priority = false

        /// The connection of the current generation, once it is on screen and connected.
        var currentLive: SessionConnection? {
            guard let live, liveGeneration == generation, candidate == nil else { return nil }
            return live
        }
    }

    private let factory: SessionConnectionFactory
    private let events: Events
    private let now: @Sendable () -> ContinuousClock.Instant
    private let scheduler: ReconnectScheduler?
    private let inputGrace: Duration
    private let inputMaxAge: Duration
    private let state: Mutex<State>

    /// - Parameter scheduler: shared by the app's sessions; spreads their reconnects (see
    ///   `ReconnectScheduler`). `nil`: every attempt starts at once.
    /// - Parameter inputGrace: how long after a wake-up typed keys count as typed for the
    ///   screen shown (tests widen it; the pump measures it in real time).
    /// - Parameter inputMaxAge: how old those keys may be when the replacement connection
    ///   is there (`heldInputMaxAge`; also measured in real time, so tests that are not
    ///   about this limit widen it: a loaded machine takes seconds over a hand-over).
    public init(
        policy: ReconnectPolicy = ReconnectPolicy(), resumesRemoteSession: Bool, restored: Bool = false,
        size: TerminalSize = TerminalSize(cols: 80, rows: 24), factory: SessionConnectionFactory,
        events: Events = Events(), scheduler: ReconnectScheduler? = nil, inputGrace: Duration = SessionWake.grace,
        inputMaxAge: Duration = SessionRuntime.heldInputMaxAge,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.factory = factory
        self.events = events
        self.now = now
        self.scheduler = scheduler
        self.inputGrace = inputGrace
        self.inputMaxAge = inputMaxAge
        state = Mutex(
            State(
                machine: ReconnectMachine(
                    policy: policy, resumesRemoteSession: resumesRemoteSession, restored: restored),
                size: size))
    }

    deinit {
        let slot = state.withLock { state -> Slot in
            state.timer?.cancel()
            state.attemptTask?.cancel()
            state.frameTask?.cancel()
            state.speculation?.task?.cancel()
            return state.slot
        }
        if slot == .held { scheduler?.release() }
    }

    public var resumeStrategy: ResumeStrategy { factory.resumeStrategy }

    public var snapshot: Snapshot {
        state.withLock { state in
            var link: SessionLinkState?
            if state.machine.phase == .connected, state.currentLive?.resumable?.isRoaming == true {
                link = SessionLinkState(
                    silentSince: state.suspended ? nil : state.silentSince,
                    networkAvailable: state.networkSatisfied,
                    offlineSince: state.suspended ? nil : state.offlineSince)
            }
            var resumingSince: ContinuousClock.Instant?
            if case .reconnecting(attempt: 1) = state.machine.phase { resumingSince = state.resumingSince }
            return Snapshot(
                phase: state.machine.phase, notice: state.machine.notice, live: state.live,
                liveIsCurrent: state.live != nil && state.liveGeneration == state.generation
                    && state.candidate == nil,
                transportState: state.transportState, mode: state.mode, link: link,
                fallback: state.machine.phase == .connected ? state.fallback : nil, resumingSince: resumingSince,
                wakingSince: state.wakingSince)
        }
    }

    public var phase: SessionPhase { state.withLock { $0.machine.phase } }

    // MARK: Inputs

    /// The grid size new attempts ask for. (The live connection is resized by the view
    /// through its pump.)
    public func setSize(_ size: TerminalSize) {
        state.withLock { $0.size = size }
    }

    /// Starts the first connection. Does nothing when already started.
    public func start() {
        let time = now()
        let resumes = factory.resumeStrategy == .resumeInPlace
        state.withLock { state in
            if resumes, state.machine.phase == .idle, state.machine.isRestored { state.resumingSince = time }
        }
        drive { $0.start(now: $1) }
    }

    /// One interactive attempt, now (Retry, Reopen, Sign in).
    public func userRetry() {
        drive { $0.userRetry(now: $1) }
    }

    /// Closes the session for good.
    public func close() {
        drive { machine, _ in machine.userClosed() }
    }

    /// A new connection now, whatever the phase (also from `connected`): "Retry Mosh" on a
    /// session that fell back to SSH, "New session" on a Mosh session whose server stays
    /// silent. The current connection is closed, which ends a Mosh session on the server.
    public func restart() {
        drive { $0.userRestart(now: $1) }
    }

    public func backgrounded() {
        let time = now()
        let (roaming, speculative) = state.withLock {
            state -> ((any ResumableTransport)?, TerminalSessionPump?) in
            state.suspended = true
            state.backgroundedAt = time
            // A connection prepared on speculation would be stale after the pause; the
            // return prepares a new one if it is still wanted.
            var speculative: TerminalSessionPump?
            if let speculation = state.speculation, !speculation.adopted {
                speculation.task?.cancel()
                speculative = speculation.connection?.pump
                state.speculation = nil
            }
            guard let resumable = state.currentLive?.resumable, resumable.isRoaming else { return (nil, speculative) }
            return (resumable, speculative)
        }
        if let speculative {
            Task.detached { await speculative.close() }
        }
        if let roaming {
            // The snapshot a later process resumes from, while we still run. Once more a
            // moment later: leaving the app often sends something (the keyboard goes away
            // and the terminal's size changes), and the snapshot should know that the
            // server has it (docs/mosh.md, rule P-6: the resume is quicker then).
            Task.detached {
                await roaming.prepareForSuspension()
                try? await Task.sleep(for: .seconds(1))
                await roaming.prepareForSuspension()
            }
        }
        drive { machine, _ in machine.backgrounded() }
    }

    /// The app is back.
    ///
    /// - Parameters:
    ///   - pausedFor: how long the process was suspended (`SuspensionDetector`); `nil`:
    ///     the time since `backgrounded()`.
    ///   - priority: this is the session on screen; it goes first in the scheduler.
    public func foregrounded(pausedFor: Duration? = nil, priority: Bool = false) {
        let time = now()
        let pause = state.withLock { state -> Duration in
            state.suspended = false
            state.resumedAt = time
            // A probe that ran across the suspension measured the suspension: void.
            state.wakeEpoch += 1
            state.probing = false
            state.priority = priority
            // Neither silence nor "no network" counts the time the app was away.
            if let since = state.silentSince, since < time { state.silentSince = time }
            if let since = state.offlineSince, since < time { state.offlineSince = time }
            return pausedFor ?? state.backgroundedAt.map { max(.zero, time - $0) } ?? .zero
        }
        let reconnects = factory.resumeStrategy == .reconnect
        drive(wake: time) { machine, now in
            let effects = machine.foregrounded(now: now, pausedFor: pause)
            guard effects.isEmpty, reconnects, machine.racesAfter(pause: pause) else { return effects }
            return machine.restartStuckAttempt(now: now)
        }
    }

    public func networkChanged(satisfied: Bool) {
        let time = now()
        state.withLock { state in
            state.networkSatisfied = satisfied
            state.offlineSince = satisfied ? nil : (state.offlineSince ?? time)
        }
        drive(wake: satisfied ? time : nil) { $0.networkChanged(satisfied: satisfied, now: $1) }
    }

    /// The chip showed the one-off notice.
    public func clearNotice() {
        state.withLock { $0.machine.clearNotice() }
        events.onChange()
    }

    // MARK: Machine driving

    /// What has to happen outside the lock.
    private struct Work {
        var close: [TerminalSessionPump] = []
        var connect: (mode: ReconnectMachine.ConnectMode, generation: Int, size: TerminalSize)?
        var probe: (pump: TerminalSessionPump, generation: Int, epoch: Int, timeout: Duration)?
        /// Instead of a probe, for a roaming connection.
        var rebind: (any ResumableTransport)?
        var schedule: Duration?
        /// Start a speculative connection (`Speculation.id`) after this long.
        var preconnect: (id: Int, after: Duration)?
        /// Start the session of a connection that a reconnect took over, already signed in.
        var start: (connection: SessionConnection, generation: Int)?
        /// Hold the input of this pump (the connection is being checked).
        var hold: TerminalSessionPump?
        /// Write the held input of this pump (its connection answered).
        var release: TerminalSessionPump?
        /// Drop the held input of these pumps (their connection is gone for good).
        var dropHeld: [TerminalSessionPump] = []
        /// The new connection's program shows its first screen: replay what was typed on the
        /// old screen, if the rules allow it.
        var handOver: (from: TerminalSessionPump, to: TerminalSessionPump)?
        var releaseSlot = false
        var priorityResolved = false
    }

    /// - Parameter wake: the effects belong to a wake-up (return to the foreground, a
    ///   network change) that began then: probes and automatic attempts start one.
    private func drive(
        wake: ContinuousClock.Instant? = nil,
        _ step: (inout ReconnectMachine, ContinuousClock.Instant) -> [ReconnectMachine.Effect]
    ) {
        let time = now()
        let work = state.withLock { state -> Work in
            let effects = step(&state.machine, time)
            var work = Self.plan(effects, in: &state, wake: wake, factory: factory)
            Self.tidy(&state, &work)
            return work
        }
        perform(work)
        events.onChange()
    }

    /// Applies the effects to the state and collects the I/O for after the lock.
    private static func plan(
        _ effects: [ReconnectMachine.Effect], in state: inout State, wake: ContinuousClock.Instant? = nil,
        factory: SessionConnectionFactory
    ) -> Work {
        var work = Work()
        /// The old connection was closed or replaced: a speculation that no reconnect took
        /// over is of no use.
        var dropSpeculation = false
        var adopted = false
        for effect in effects {
            switch effect {
            case .cancelSchedule:
                state.timer?.cancel()
                state.timer = nil
                work.schedule = nil
            case .schedule(let delay):
                state.timer?.cancel()
                state.timer = nil
                work.schedule = delay
            case .closeTransport:
                state.generation += 1
                state.attemptTask?.cancel()
                state.attemptTask = nil
                state.frameTask?.cancel()
                state.frameTask = nil
                if let candidate = state.candidate { work.close.append(candidate.pump) }
                state.candidate = nil
                // The engine stays for its last screen.
                if let live = state.live { work.close.append(live.pump) }
                state.silentSince = nil
                state.fallback = nil
                state.probing = false
                work.connect = nil
                work.probe = nil
                work.rebind = nil
                work.start = nil
                dropSpeculation = true
            case .connect(let mode):
                state.generation += 1
                state.attemptTask?.cancel()
                state.attemptTask = nil
                state.frameTask?.cancel()
                state.frameTask = nil
                if let candidate = state.candidate { work.close.append(candidate.pump) }
                state.candidate = nil
                if let live = state.live { work.close.append(live.pump) }
                state.mode = mode
                state.transportState = .connecting
                state.silentSince = nil
                state.fallback = nil
                state.probing = false
                work.probe = nil
                work.rebind = nil
                work.start = nil
                if mode == .automatic, wake != nil, state.wakingSince == nil { state.wakingSince = wake }
                if mode == .automatic, var speculation = state.speculation {
                    // The connection prepared on speculation is this attempt.
                    speculation.adopted = true
                    speculation.token.generation.withLock { $0 = state.generation }
                    adopted = true
                    work.connect = nil
                    if let connection = speculation.connection {
                        state.candidate = connection
                        if speculation.ready {
                            work.start = (connection, state.generation)
                            state.speculation = nil
                            continue
                        }
                    }
                    state.speculation = speculation
                } else {
                    work.connect = (mode, state.generation, state.size)
                    dropSpeculation = true
                }
            case .probe(let timeout):
                if let live = state.live, state.liveGeneration == state.generation {
                    if let resumable = live.resumable, resumable.isRoaming {
                        // The remote session is still there, whatever happened to our
                        // socket: send from where we are now and let the protocol resume.
                        work.rebind = resumable
                    } else {
                        work.probe = (live.pump, state.generation, state.wakeEpoch, timeout)
                        state.probing = true
                        if state.wakingSince == nil { state.wakingSince = wake }
                        if wake != nil { work.hold = live.pump }
                    }
                }
            case .preconnect(let delay):
                // Only where a reconnect builds a new connection of the same kind (SSH), the
                // live one is the current one, and nothing is prepared yet.
                guard factory.resumeStrategy == .reconnect, state.speculation == nil, state.candidate == nil,
                    let live = state.live, state.liveGeneration == state.generation, live.resumable == nil,
                    state.machine.phase == .connected
                else { continue }
                let id = state.nextSpeculationID
                state.nextSpeculationID += 1
                state.speculation = Speculation(id: id, token: AttemptToken(generation: nil))
                work.preconnect = (id, delay)
            }
        }
        if dropSpeculation, !adopted, let speculation = state.speculation {
            speculation.task?.cancel()
            if let connection = speculation.connection { work.close.append(connection.pump) }
            state.speculation = nil
        }
        return work
    }

    /// Ends what is over after a step: the wake-up, the held input, the scheduler slot.
    private static func tidy(_ state: inout State, _ work: inout Work) {
        if let speculation = state.speculation, !speculation.adopted, state.machine.phase != .connected {
            // The old connection went away without a reconnect taking this one over (a
            // backoff, no network, closed): a signed-in connection must not linger.
            speculation.task?.cancel()
            if let connection = speculation.connection { work.close.append(connection.pump) }
            state.speculation = nil
        }
        let reconnecting: Bool
        switch state.machine.phase {
        case .reconnecting: reconnecting = true
        case .connected: reconnecting = state.candidate != nil
        default: reconnecting = false
        }
        let busy = reconnecting || state.speculation != nil || state.probing
        if state.wakingSince != nil, !busy {
            state.wakingSince = nil
        }
        if state.slot == .held, !reconnecting, state.speculation == nil {
            state.slot = .none
            work.releaseSlot = true
        }
        if state.priority, state.wakingSince == nil {
            state.priority = false
            work.priorityResolved = true
        }
        if !reconnecting, !state.probing, state.machine.phase != .connected, let live = state.live {
            // Nothing will take the held keys any more.
            work.dropHeld.append(live.pump)
        }
    }

    private func perform(_ work: Work) {
        for pump in work.close {
            Task.detached { await pump.close() }
        }
        if let pump = work.hold {
            pump.holdInput(acceptingFor: inputGrace)
        }
        if let pump = work.release {
            pump.releaseHeldInput()
        }
        for pump in work.dropHeld {
            _ = pump.takeHeldInput()
        }
        if let handOver = work.handOver {
            handOverHeld(from: handOver.from, to: handOver.to)
        }
        if work.releaseSlot { scheduler?.release() }
        if work.priorityResolved { scheduler?.priorityResolved() }
        if work.schedule != nil {
            // The task reads the deadline from the phase, so a schedule that was replaced
            // while this one was being set up cannot leave the session waiting forever.
            // It sleeps for the time left on the runtime's clock (not until an instant of
            // the system's), so that a clock that jumped (the app was suspended) is honoured.
            let task = Task.detached { [weak self] in
                while !Task.isCancelled {
                    guard let left = self?.timeLeftWaiting() else { return }
                    if left > .zero { try? await Task.sleep(for: left) }
                    guard !Task.isCancelled, let self else { return }
                    self.drive { $0.timerFired(now: $1) }
                    // Still waiting with a deadline in the past: paused (background).
                    guard case .waiting(_, let next) = self.phase, next > self.now() else { return }
                }
            }
            let stale = state.withLock { state -> Bool in
                guard case .waiting = state.machine.phase else { return true }
                state.timer?.cancel()
                state.timer = task
                return false
            }
            if stale { task.cancel() }
        }
        if let rebind = work.rebind {
            Task.detached { await rebind.rebind() }
        }
        if let probe = work.probe {
            Task.detached { [weak self] in
                // A transport without a probe is taken to be alive; its own state stream
                // reports a loss.
                let alive = await probe.pump.probeLiveness(timeout: probe.timeout) ?? true
                self?.probeFinished(alive: alive, generation: probe.generation, epoch: probe.epoch)
            }
        }
        if let preconnect = work.preconnect {
            let task = Task<Void, Never>.detached { [weak self] in
                await self?.speculate(id: preconnect.id, after: preconnect.after)
            }
            let stale = state.withLock { state -> Bool in
                guard state.speculation?.id == preconnect.id else { return true }
                state.speculation?.task = task
                return false
            }
            if stale { task.cancel() }
        }
        if let start = work.start {
            begin(start.connection, generation: start.generation)
        }
        if let connect = work.connect {
            let task = Task<Void, Never>.detached { [weak self] in
                guard let self else { return }
                await self.attempt(mode: connect.mode, generation: connect.generation, size: connect.size)
            }
            let stale = state.withLock { state -> Bool in
                guard state.generation == connect.generation else { return true }
                state.attemptTask = task
                return false
            }
            if stale { task.cancel() }
        }
    }

    /// The time left before the next automatic attempt; `nil` when not waiting.
    private func timeLeftWaiting() -> Duration? {
        let time = now()
        return state.withLock { state -> Duration? in
            guard case .waiting(_, let until) = state.machine.phase else { return nil }
            return until - time
        }
    }

    private func probeFinished(alive: Bool, generation: Int, epoch: Int) {
        let time = now()
        let work = state.withLock { state -> Work? in
            guard generation == state.generation else { return nil }
            if epoch != state.wakeEpoch {
                // The probe ran across a suspension; the return started another one.
                return nil
            }
            state.probing = false
            // Dead: the machine reconnects, taking over a speculative connection if there is
            // one (`plan`).
            var work = Self.plan(state.machine.probeFinished(alive: alive, now: time), in: &state, factory: factory)
            if alive {
                // The old connection works: whatever was typed goes to it, and a new
                // connection prepared meanwhile is closed before it started anything.
                if let speculation = state.speculation, !speculation.adopted {
                    speculation.task?.cancel()
                    if let connection = speculation.connection { work.close.append(connection.pump) }
                    state.speculation = nil
                }
                if let live = state.live { work.release = live.pump }
            }
            Self.tidy(&state, &work)
            return work
        }
        guard let work else { return }
        perform(work)
        events.onChange()
    }

    // MARK: Speculative connection

    /// Waits `delay`, takes a scheduler slot, builds the next connection and signs it in
    /// without starting its session. Then either a reconnect already took it over (start
    /// its session), or it is ready first (the old connection counts as dead), or it is
    /// thrown away.
    private func speculate(id: Int, after delay: Duration) async {
        if delay > .zero { try? await Task.sleep(for: delay) }
        guard !Task.isCancelled, isSpeculating(id) else { return }
        guard await acquireSlot(stillWanted: { [weak self] in self?.isSpeculating(id) ?? false }) else { return }
        guard let (token, size) = state.withLock({ state -> (AttemptToken, TerminalSize)? in
            guard let speculation = state.speculation, speculation.id == id else { return nil }
            return (speculation.token, state.size)
        }) else { return }

        let made = await factory.make(.automatic, size, callbacks(for: token))
        let connection: SessionConnection
        switch made {
        case .failure(let error):
            speculationFailed(id: id, error: error, connection: nil)
            return
        case .success(let built):
            connection = built
        }
        enum Next { case discard, prepare, startAdopted(Int) }
        let next = state.withLock { state -> Next in
            guard var speculation = state.speculation, speculation.id == id else { return .discard }
            speculation.connection = connection
            if speculation.adopted {
                guard let generation = speculation.token.value, generation == state.generation else {
                    state.speculation = nil
                    return .discard
                }
                state.candidate = connection
                if !connection.pump.canPrepare {
                    state.speculation = nil
                    return .startAdopted(generation)
                }
            } else if !connection.pump.canPrepare {
                // Cannot sign in without starting the session: no speculation.
                state.speculation = nil
                return .discard
            }
            state.speculation = speculation
            return .prepare
        }
        switch next {
        case .discard:
            await connection.pump.close()
            tidyUp()
            return
        case .startAdopted(let generation):
            begin(connection, generation: generation)
            return
        case .prepare:
            break
        }

        let prepared = await connection.pump.prepare()
        if case .failure(let error)? = prepared {
            speculationFailed(id: id, error: error, connection: connection)
            return
        }
        let time = now()
        enum Outcome { case discard, start(Int), work(Work) }
        let outcome = state.withLock { state -> Outcome in
            guard var speculation = state.speculation, speculation.id == id else { return .discard }
            speculation.ready = true
            if speculation.adopted {
                state.speculation = nil
                guard let generation = speculation.token.value, generation == state.generation else {
                    return .discard
                }
                return .start(generation)
            }
            // Signed in before the probe answered: the old connection counts as dead, and
            // the reconnect that follows takes this one over.
            state.speculation = speculation
            state.probing = false
            var work = Self.plan(
                state.machine.probeFinished(alive: false, now: time), in: &state, factory: factory)
            Self.tidy(&state, &work)
            return .work(work)
        }
        switch outcome {
        case .discard:
            await connection.pump.close()
            tidyUp()
        case .start(let generation):
            begin(connection, generation: generation)
            events.onChange()
        case .work(let work):
            perform(work)
            events.onChange()
        }
    }

    private func isSpeculating(_ id: Int) -> Bool {
        state.withLock { $0.speculation?.id == id }
    }

    /// The speculative connection could not be built or signed in. Not yet taken over: the
    /// probe decides. Taken over: the attempt failed.
    private func speculationFailed(id: Int, error: TransportError, connection: SessionConnection?) {
        let time = now()
        let work = state.withLock { state -> Work? in
            guard let speculation = state.speculation, speculation.id == id else { return nil }
            state.speculation = nil
            var work: Work
            if speculation.adopted, let generation = speculation.token.value, generation == state.generation {
                state.transportState = .failed(error)
                work = Self.plan(state.machine.transportChanged(.failed(error), now: time), in: &state, factory: factory)
            } else {
                work = Work()
            }
            if let connection { work.close.append(connection.pump) }
            Self.tidy(&state, &work)
            return work
        }
        if let work {
            perform(work)
            events.onChange()
        } else if let connection {
            Task.detached { await connection.pump.close() }
        }
    }

    /// Re-evaluates what is over (after a speculation was dropped outside a step).
    private func tidyUp() {
        let work = state.withLock { state -> Work in
            var work = Work()
            Self.tidy(&state, &work)
            return work
        }
        perform(work)
    }

    // MARK: Scheduler

    /// Takes a slot for a reconnect if there is a scheduler and this session holds none.
    /// `false` when the reconnect is no longer wanted.
    private func acquireSlot(stillWanted: @escaping @Sendable () -> Bool) async -> Bool {
        guard let scheduler else { return true }
        let priority = state.withLock { state -> Bool? in
            guard state.slot == .none else { return nil }
            state.slot = .waiting
            return state.priority
        }
        guard let priority else { return true }
        let got = await scheduler.acquire(priority: priority)
        let keep = state.withLock { state -> Bool in
            guard got else {
                if state.slot == .waiting { state.slot = .none }
                return false
            }
            state.slot = .held
            return true
        }
        guard keep else { return false }
        if !stillWanted() {
            tidyUp()
            return false
        }
        return true
    }

    // MARK: One attempt

    private func callbacks(for token: AttemptToken) -> TerminalSessionPump.Callbacks {
        let events = self.events
        let isCurrent: @Sendable () -> Bool = { [weak self] in
            guard let generation = token.value else { return false }
            return self?.state.withLock { $0.generation == generation } ?? false
        }
        return TerminalSessionPump.Callbacks(
            onState: { [weak self] state in
                guard let generation = token.value else { return }
                self?.transportChanged(state, generation: generation)
            },
            onTitle: { title in if isCurrent() { events.onTitle(title) } },
            onOutput: { if isCurrent() { events.onOutput() } },
            onBell: { if isCurrent() { events.onBell() } },
            onClipboardWrite: { write in if isCurrent() { events.onClipboardWrite(write) } })
    }

    private func attempt(mode: ReconnectMachine.ConnectMode, generation: Int, size: TerminalSize) async {
        if mode == .automatic {
            let wanted: @Sendable () -> Bool = { [weak self] in
                self?.state.withLock { $0.generation == generation } ?? false
            }
            guard await acquireSlot(stillWanted: wanted), wanted() else { return }
        }
        let token = AttemptToken(generation: generation)
        let made = await factory.make(mode, size, callbacks(for: token))
        switch made {
        case .failure(let error):
            transportChanged(.failed(error), generation: generation)
        case .success(let connection):
            let adopted = state.withLock { state -> Bool in
                guard state.generation == generation else { return false }
                state.candidate = connection
                // Nothing was ever shown: the first attempt's (empty) screen is.
                if state.live == nil {
                    state.live = connection
                    state.liveGeneration = generation
                    state.candidate = nil
                }
                return true
            }
            guard adopted else {
                await connection.pump.close()
                return
            }
            events.onChange()
            begin(connection, generation: generation)
        }
    }

    /// Listens to the connection's link (roaming transports) and starts its pump.
    private func begin(_ connection: SessionConnection, generation: Int) {
        if let resumable = connection.resumable {
            Task.detached { [weak self] in
                for await event in resumable.linkEvents {
                    guard let self else { return }
                    self.linkChanged(event, generation: generation)
                }
            }
        }
        connection.pump.start()
    }

    private func linkChanged(_ event: SessionLinkEvent, generation: Int) {
        let time = now()
        let changed = state.withLock { state -> Bool in
            guard generation == state.generation else { return false }
            let old = state.silentSince
            switch event {
            case .inContact:
                state.silentSince = nil
            case .noContact(let silence):
                var since = time - silence
                if let resumedAt = state.resumedAt, since < resumedAt { since = resumedAt }
                // An earlier report of the same silence stands.
                if old == nil { state.silentSince = since }
            }
            return old != state.silentSince
        }
        if changed { events.onChange() }
    }

    private func transportChanged(_ new: ConnectionState, generation: Int) {
        let time = now()
        var frameWait: SessionConnection?
        let work = state.withLock { state -> Work? in
            guard generation == state.generation else { return nil }
            state.transportState = new
            // The transport of this generation's attempt.
            let resumable =
                state.candidate?.resumable ?? (state.liveGeneration == generation ? state.live?.resumable : nil)
            var replaced: TerminalSessionPump?
            if new == .connected, let candidate = state.candidate {
                if candidate.resumable == nil, state.live != nil {
                    // A new program (SSH): keep the old screen until it painted its first.
                    frameWait = candidate
                } else {
                    replaced = state.live?.pump
                    state.live = candidate
                    state.liveGeneration = generation
                    state.candidate = nil
                }
            }
            var work: Work
            if new == .connected {
                state.silentSince = nil
                state.resumingSince = nil
                state.fallback = resumable?.fallback
                work = Self.plan(
                    state.machine.transportChanged(
                        new, resumedRemoteSession: resumable?.continuedRemoteSession ?? false, now: time),
                    in: &state, factory: factory)
            } else if new.isTerminal, let end = resumable?.remoteEnd {
                // Not a lost connection: the remote session itself is over.
                work = Self.plan(state.machine.remoteSessionEnded(end, now: time), in: &state, factory: factory)
            } else {
                work = Self.plan(state.machine.transportChanged(new, now: time), in: &state, factory: factory)
            }
            if frameWait != nil {
                state.frameTask?.cancel()
                state.frameTask = nil
            }
            if let replaced { work.dropHeld.append(replaced) }
            Self.tidy(&state, &work)
            return work
        }
        guard let work else { return }
        perform(work)
        if let frameWait {
            let task = Task<Void, Never>.detached { [weak self] in
                _ = await frameWait.pump.waitForFirstFrame(quiet: Self.firstFrameQuiet, limit: Self.firstFrameLimit)
                guard !Task.isCancelled else { return }
                self?.showCandidate(generation: generation)
            }
            let stale = state.withLock { state -> Bool in
                guard state.generation == generation, state.candidate?.pump === frameWait.pump else { return true }
                state.frameTask = task
                return false
            }
            if stale { task.cancel() }
        }
        events.onChange()
    }

    /// The new connection's program painted its first screen: it replaces the old one.
    private func showCandidate(generation: Int) {
        let work = state.withLock { state -> Work? in
            guard state.generation == generation, let candidate = state.candidate,
                state.machine.phase == .connected
            else { return nil }
            var work = Work()
            if let old = state.live { work.handOver = (old.pump, candidate.pump) }
            state.live = candidate
            state.liveGeneration = generation
            state.candidate = nil
            state.frameTask = nil
            Self.tidy(&state, &work)
            return work
        }
        guard let work else { return }
        perform(work)
        events.onChange()
    }

    /// Hands the keys held on the old screen to the new connection, if the rules allow it
    /// (see the type's documentation); drops them otherwise.
    private func handOverHeld(from old: TerminalSessionPump, to new: TerminalSessionPump) {
        guard let held = old.takeHeldInput() else { return }
        let resumes = state.withLock { $0.machine.resumesRemoteSession }
        guard Self.mayReplay(held, resumesRemoteSession: resumes, now: .now, maxAge: inputMaxAge) else { return }
        new.sendInput(held.bytes)
    }

    /// Whether keys held during a wake-up may go to the replacement connection.
    static func mayReplay(
        _ held: TerminalSessionPump.HeldInput, resumesRemoteSession: Bool, now: ContinuousClock.Instant,
        maxAge: Duration = heldInputMaxAge
    ) -> Bool {
        guard resumesRemoteSession, !held.isIncomplete, !held.bytes.isEmpty,
            held.bytes.count <= heldInputMaxBytes, let first = held.firstTypedAt
        else { return false }
        return now - first <= maxAge
    }
}
