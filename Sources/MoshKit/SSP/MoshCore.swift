import Foundation

/// The Mosh client as a deterministic state machine without I/O.
///
/// Inputs: received datagrams, user bytes, resize, shutdown and timer ticks, each with the
/// current time in milliseconds from an injected monotonic clock. Outputs (collected by
/// ``drain()``): datagrams to send, host bytes for the terminal, and events. ``nextWakeup``
/// says when the next ``tick(now:)`` is due.
///
/// Layers inside: datagram crypto and replay window, fragmentation, zlib, the SSP sender for
/// user input and the SSP receiver for host output. See `docs/mosh.md`.
///
/// Security: holds the session key (inside the cipher); nothing here logs.
struct MoshCore {
    // MARK: Configuration

    struct Config: Sendable {
        var rtt = RTTEstimator.Limits()
        /// Largest UDP payload we send. 1200 stays below the IPv6 minimum MTU (1280) minus
        /// IPv6 and UDP headers, also inside common tunnels.
        var maxDatagramSize = 1200
        /// Wait this long after the first unsent keystroke to batch what follows. Just
        /// enough to join bytes that are written back to back; the stock client's key
        /// datagram leaves 1.5 to 2 ms after the key (rule T-7). Keys typed faster than
        /// the send interval are batched by that interval instead.
        var collectInterval: UInt64 = 1
        /// Acknowledge a newly applied host state after this delay. 0, unlike stock's
        /// 100 ms: the server builds its next frame on the state we acknowledged, and we can
        /// only use a frame built on the state we hold (rule T-8, `docs/mosh.md`).
        var ackDelay: UInt64 = 0
        /// Minimum spacing of repeated acknowledgements for states we cannot use.
        var repeatAckInterval: UInt64 = 20
        /// Send something at least this often (paper: 3 s).
        var heartbeatInterval: UInt64 = 3000
        /// Report "no contact" after this much silence from the server.
        var noContactThreshold: UInt64 = 5000
        /// Give up waiting for the shutdown acknowledgement after this long.
        var shutdownTimeout: UInt64 = 3000
        var shutdownResendInterval: UInt64 = 100
        /// Sender: at most this many unacknowledged input states (paper: 32).
        var maxUnackedStates = 32
        /// Sender: at most this many input bytes beyond the acknowledged state per datagram set.
        var inputWindowBytes = 16 * 1024
        /// Input queue cap; ``userInput(_:now:)`` refuses more.
        var maxPendingInputBytes = 16 * 1024 * 1024
        /// Largest decompressed transport instruction accepted.
        var maxInstructionBytes = 16 * 1024 * 1024
        /// Random padding of 0…chaffMax bytes per instruction (stock sends 0…16).
        var chaffMax = 16
        /// Resume: time between two resize nudges while waiting for a repaint.
        var resumeNudgeInterval: UInt64 = 1500
        /// After a resume, when the server's first word names the number of our first state
        /// but brings no repaint: the state it holds under that number may be one of the
        /// process before us, without our nudge. The next nudge follows after this time.
        var resumeDoubtInterval: UInt64 = 300
        /// After a size was sent, the next one waits until we hold a host state the server
        /// made in that size, at most this long, or twice the round-trip time plus 100 ms
        /// if that is more, up to `sizeChangeWaitMax` (rule S-14).
        var sizeChangeWait: UInt64 = 300
        var sizeChangeWaitMax: UInt64 = 1000
        /// An input that arrives this much later than the tick the core asked for means the
        /// process did not run in between: it was suspended (iOS), stopped, or the device
        /// slept. The clock is expected to keep counting through that (`ContinuousClock`).
        /// See ``resumedAfterPause(now:)`` and `docs/mosh.md`, "Waking up".
        var pauseThreshold: UInt64 = 1000
        /// After a pause, "no contact" is reported when nothing was heard this long after
        /// waking up. The time spent paused is never counted as silence.
        var noContactAfterWake: UInt64 = 3000
        /// After a wake-up or a network change, until the server is heard again: the first
        /// retransmission interval (doubling as usual, up to the heartbeat interval). The
        /// old round-trip estimate is not trusted then, and the first datagrams may have
        /// left through a socket or a network that is not there any more.
        var wakeRetransmitInterval: UInt64 = 100
        /// `false` turns the wake-up handling off (no pause detection, no probe, no timing
        /// reset: a network change only sends a heartbeat at once). Only the "before"
        /// column of the wake latency benchmark uses it.
        var wakeHandling = true
        /// Keep our own copies of recent host states (``HostScreen``) and use a diff whose
        /// base is one of them, whatever the terminal shows (ADR 0019, rule S-17). `false`
        /// is the receiver as it was before: one state, the one the terminal shows. Only
        /// the "before" column of the cadence benchmark and tests of the old rules use it.
        var screenModel = true
        /// At most this many host states are held, and this many cells in all of them
        /// (the newest states win; never fewer than two states). The server builds on the
        /// newest state it saw acknowledged or on one it sent after that (rule S-18): two
        /// to four states back on any link, more only after loss.
        var maxHeldScreens = 16
        var maxHeldCells = 400_000
        /// Local echo prediction (ADR 0020). Needs the screen model: without it, and
        /// whenever the model is off, nothing is guessed.
        var prediction = MoshPrediction.adaptive
        var predictionLimits = PredictiveEcho.Limits()

        init() {}
    }

    enum Failure: Error, Equatable, Sendable {
        case invalidKey
        /// The 63-bit sequence space, or the range reserved by a snapshot, is used up.
        case sequenceExhausted
        case invalidSnapshot
    }

    enum Event: Equatable, Sendable {
        /// The first authentic datagram from the server arrived.
        case connected
        /// Nothing was heard from the server for `Config.noContactThreshold`.
        case contactLost
        case contactRestored
        /// The server ended the session (the remote program exited).
        case remoteClosed
        /// Our shutdown finished; `acknowledged` is false when the server never answered.
        case closed(acknowledged: Bool)
        case failed(Failure)
    }

    struct Output {
        var datagrams: [[UInt8]] = []
        var hostBytes: [UInt8] = []
        var events: [Event] = []
    }

    struct Statistics: Equatable, Sendable {
        var datagramsSent = 0
        var datagramsReceived = 0
        /// Failed authentication, wrong direction, replays, malformed contents.
        var datagramsRejected = 0
        var hostStatesApplied = 0
        /// Diffs dropped because their base state was not the state we hold.
        var hostDiffsWithUnknownBase = 0
        /// Diffs from an earlier state that began with exactly what the terminal got since
        /// then, so that only their rest was needed (rule S-13).
        var hostDiffsContinued = 0
        /// Of those, diffs with no rest: the state's number was taken over, nothing shown.
        var hostStatesAdopted = 0
        /// Diffs from a held state that is not the one the terminal shows: applied to our
        /// copy of that state, and the terminal got our own diff to the result (rule S-17).
        var hostDiffsRebased = 0
        /// Diffs with something outside the modelled repertoire (rule D-1). The model is
        /// dropped until the next repaint; the receiver works as it did without meanwhile.
        var hostDiffsNotModelled = 0
        /// Rebased diffs for which our own check of the differ's bytes failed, so that the
        /// terminal got a repaint instead. Expected to stay 0 (the tests require it).
        var hostDiffsRepainted = 0
        /// Most host states held at once, and the most states a diff's base was behind
        /// the state the terminal showed.
        var maxHeldScreens = 0
        var maxBaseLag = 0
        /// Pauses of the process that were noticed (rule T-11).
        var pausesDetected = 0
        /// Wake probes sent: input states that only repeat the terminal size (rule S-15).
        var wakeProbesQueued = 0
        /// Local echo prediction: guesses made, shown, confirmed and withdrawn.
        var prediction = PredictiveEcho.Statistics()
        /// Times the terminal was sent bytes that draw, change or take back guesses.
        var predictionUpdates = 0
    }

    /// Margin between the newest used sequence number and a snapshot's `sequenceFloor`.
    static let snapshotSequenceMargin: UInt64 = 1 << 40
    /// A resumed session starts at `wallClockMilliseconds << resumeClockShift` (or the
    /// snapshot's floor if that is higher) plus a random offset below `1 << resumeClockShift`.
    static let resumeClockShift: UInt64 = 20
    /// Resume refuses to start above this, so that the 63-bit space cannot run out soon after.
    static let maxResumeSequence: UInt64 = 1 << 62

    // MARK: State

    private let config: Config
    private let codec: DatagramCodec
    private var random: any RandomNumberGenerator

    // Datagram layer
    private var nextSequence: UInt64
    /// Exclusive upper bound for `nextSequence`: the lowest floor handed out in a snapshot.
    private var sequenceCeiling: UInt64 = DatagramCodec.maxSequence
    private var nextFragmentID: UInt64
    private var replay = ReplayWindow()
    private var assembler: FragmentAssembler
    private(set) var rtt: RTTEstimator
    /// The newest timestamp of the server and when it arrived, until echoed.
    private var savedTimestamp: (value: UInt16, receivedAt: UInt64)?

    // Sender (user input)
    private var nextStateNumber: UInt64
    /// The first state number allocated by this process.
    private let firstOwnStateNumber: UInt64
    /// No state number below this is allocated after the first one (see `init(resuming:)`).
    private let stateNumberFloor: UInt64
    private(set) var inputAcked: UInt64
    /// Actions after `inputAcked`, oldest first.
    private var pending: [UserAction] = []
    private var pendingBytes = 0
    /// Unacknowledged states we sent: `actionCount` is how many of `pending` each one covers.
    private var sent: [(number: UInt64, actionCount: Int)] = []
    private var firstUnsentAt: UInt64?
    private var lastSendAt: UInt64?
    /// The last send that carried a new input state. Only these count for the send
    /// interval: an acknowledgement must not hold back the next keystroke.
    private var lastDataSendAt: UInt64?
    private var retransmitAttempts = 0
    private var sendImmediately = false
    private var ackDeadline: UInt64?

    // Receiver (host output)
    private(set) var hostState: UInt64
    /// Rule S-13. The states the terminal went through, oldest first, each with the
    /// position in `fedLog` at which the terminal was in that state; the last entry is
    /// `hostState`. A diff from one of them that starts with the bytes fed since then
    /// continues from where the terminal is.
    private var passedStates: [(number: UInt64, offset: Int)] = []
    /// The terminal bytes delivered since the oldest entry of `passedStates`.
    private var fedLog: [UInt8] = []
    /// False after a resume until a full repaint arrived: we hold no screen then.
    private(set) var receiverSynced: Bool
    /// Our copies of recent host states, oldest first (ADR 0019). When the one for
    /// `hostState` is among them it is what the terminal shows, and a diff from any of
    /// them can be used. Empty while the model is off: before the repaint of a resume,
    /// and after a diff that could not be modelled.
    private var heldScreens: [HeldScreen] = []

    private struct HeldScreen {
        var number: UInt64
        var screen: HostScreen
        /// The newest input state the remote program had seen in this host state.
        var echoAck: UInt64?
    }

    // Prediction (ADR 0020)
    private var prediction: PredictiveEcho
    /// What the terminal shows while that is not our copy of `hostState`: that copy with
    /// the visible guesses over it. `nil`: the terminal shows the host state itself, and
    /// the server's bytes may go to it as they are.
    private var overlay: HostScreen?
    /// Key bytes ever queued, and those in input states the server acknowledged: a guess
    /// is tied to the input state that carries its key by counting bytes.
    private var keyBytesQueued: UInt64 = 0
    private var keyBytesAcked: UInt64 = 0

    /// The size the server starts with, before it hears ours (rule S-19).
    static let initialServerSize = (cols: 80, rows: 24)

    // Resume
    private let resumed: Bool
    /// False after a resume until the server told us which input state it holds.
    private(set) var inputSynced: Bool
    private var heldKeys: [UInt8] = []
    private var nextNudgeAt: UInt64?
    private var nudgeCount = 0
    /// Resume: the host state that was adopted from the repaint for the nudge size,
    /// until the repaint for the wanted size arrived. The server builds that repaint on
    /// this state, while a frame without content (the echo acknowledgement of the nudge)
    /// may already have moved us past it.
    private var resumeRepaintBase: UInt64?

    // Session
    /// The size the terminal wants.
    private(set) var cols: Int
    private(set) var rows: Int
    /// The size that was put into the input queue last.
    private var submittedSize: (cols: Int, rows: Int)
    /// Set while the server's repaint for `submittedSize` is awaited: when it was submitted.
    /// The next size is held back meanwhile. Two size changes that reach the server
    /// together and end at its old size cause no repaint at all (rule S-14), while the
    /// terminal on our side has been resized twice.
    private var sizeSubmittedAt: UInt64?
    /// The first input state that carried `submittedSize`, once it was sent. A host state
    /// the server made after it had that input state has the submitted size.
    private var sizeCarriedBy: UInt64?
    private var hadContact = false
    private var contactLost = false
    private var lastHeardAt: UInt64
    /// How much silence after `lastHeardAt` means "no contact": the configured threshold,
    /// or the shorter one after a pause (then `lastHeardAt` is the time of waking up).
    private var silenceLimit: UInt64
    /// Set by a wake-up or a network change until the server is heard again: retransmit
    /// fast (`Config.wakeRetransmitInterval`).
    private var awaitingContactAfterWake = false
    /// When the next input is due, as told to the driver by ``nextWakeup(now:)`` after the
    /// last one. An input much later than this is a pause.
    private var expectedInputBy: UInt64?
    /// When the process last woke up from a pause. A timestamp reply that answers
    /// something we sent before that is no round-trip sample: the 16-bit clock may have
    /// wrapped any number of times meanwhile.
    private var lastWakeAt: UInt64?
    private var remoteClosed = false
    private var shutdownDeadline: UInt64?
    private(set) var isFinished = false
    private var output = Output()
    private(set) var statistics = Statistics()

    // MARK: Init

    /// A new session: the first datagram announces the terminal size.
    init(
        key: [UInt8],
        cols: Int,
        rows: Int,
        config: Config = Config(),
        now: UInt64,
        random: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) throws {
        guard let codec = try? DatagramCodec(key: key) else { throw Failure.invalidKey }
        self.config = config
        self.codec = codec
        self.random = random
        self.nextSequence = 0
        self.nextFragmentID = 1
        self.assembler = FragmentAssembler(maxTotalBytes: config.maxInstructionBytes)
        self.rtt = RTTEstimator(limits: config.rtt)
        self.nextStateNumber = 1
        self.firstOwnStateNumber = 1
        self.stateNumberFloor = 0
        self.prediction = PredictiveEcho(mode: config.prediction, limits: config.predictionLimits)
        self.inputAcked = 0
        self.hostState = 0
        self.passedStates = [(0, 0)]
        if config.screenModel {
            let size = Self.initialServerSize
            self.heldScreens = [HeldScreen(number: 0, screen: HostScreen(cols: size.cols, rows: size.rows))]
        }
        self.receiverSynced = true
        self.resumed = false
        self.inputSynced = true
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.submittedSize = (self.cols, self.rows)
        self.sizeSubmittedAt = now
        self.lastHeardAt = now
        self.silenceLimit = config.noContactThreshold
        self.enqueue(.resize(cols: self.cols, rows: self.rows), now: now)
        self.firstUnsentAt = now >= config.collectInterval ? now - config.collectInterval : 0
        self.sendImmediately = true
    }

    /// Continues the session of `snapshot` (which may be stale) with a new terminal of
    /// `cols` x `rows`. `wallClockMilliseconds` is the time since the Unix epoch.
    init(
        resuming snapshot: MoshSessionSnapshot,
        cols: Int,
        rows: Int,
        config: Config = Config(),
        wallClockMilliseconds: UInt64,
        now: UInt64,
        random: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) throws {
        guard snapshot.version == MoshSessionSnapshot.currentVersion else { throw Failure.invalidSnapshot }
        guard let codec = try? DatagramCodec(key: Array(snapshot.key)) else { throw Failure.invalidKey }
        var random = random
        // Nonce safety (docs/mosh.md): above everything the snapshot's process can have used,
        // and in a range that depends on the wall clock, so that two resumes from the same
        // snapshot do not collide either.
        let clockBase = wallClockMilliseconds < (1 << 42) ? wallClockMilliseconds << Self.resumeClockShift : 0
        let (start, overflow) = max(snapshot.sequenceFloor, clockBase)
            .addingReportingOverflow(UInt64.random(in: 0..<(1 << Self.resumeClockShift), using: &random))
        guard !overflow, start < Self.maxResumeSequence else { throw Failure.sequenceExhausted }

        self.config = config
        self.codec = codec
        self.random = random
        self.nextSequence = start
        // State numbers and fragment ids also continue above everything used before: a state
        // number is only allocated together with a datagram, so it never exceeds the
        // sequence number.
        self.nextFragmentID = start
        // Except the first state (rule P-6). The server may hold input states newer than the
        // snapshot's: the process before us sent them after the snapshot was stored. A
        // state that becomes the server's newest without containing its newest so far makes
        // the stock server abort. Numbered directly after the snapshot's state, ours is
        // either the server's next one (it holds nothing newer) or is ignored (it holds
        // that number, or does not hold the base any more). Until the server's
        // acknowledgement says which state it holds, nothing else is built.
        let first = min(snapshot.inputAckedState &+ 1, start)
        self.nextStateNumber = first
        self.firstOwnStateNumber = first
        self.stateNumberFloor = start
        self.prediction = PredictiveEcho(mode: config.prediction, limits: config.predictionLimits)
        self.assembler = FragmentAssembler(maxTotalBytes: config.maxInstructionBytes)
        self.rtt = RTTEstimator(limits: config.rtt)
        self.inputAcked = snapshot.inputAckedState
        self.hostState = snapshot.hostState
        self.receiverSynced = false
        self.resumed = true
        self.inputSynced = false
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        // Unknown until the repaint: the nudges and the size request after them are
        // queued by the resume logic itself.
        self.submittedSize = (0, 0)
        self.lastHeardAt = now
        self.silenceLimit = config.noContactThreshold
        self.nextNudgeAt = now
        self.sendImmediately = true
        // A process that was just started is in the place of one that woke up (rule T-11):
        // its first datagram is easily lost while the radio or a tunnel comes up, and the
        // 1 s of an unknown round trip is long to wait with "Resuming…" on screen.
        self.awaitingContactAfterWake = config.wakeHandling
        self.advance(now: now)
    }

    // MARK: Inputs

    /// Queues user input. Returns false (and takes nothing) when the queue is full.
    /// Without `predict` nothing is guessed for these keys and the guesses on screen are
    /// taken back: the driver says so while the terminal is not reading its output.
    @discardableResult
    mutating func userInput(_ bytes: [UInt8], now: UInt64, predict: Bool = true) -> Bool {
        self.notePauseIfAny(now: now)
        guard !self.isClosing, !bytes.isEmpty else { return self.isClosing ? false : true }
        guard self.pendingBytes + self.heldKeys.count + bytes.count <= self.config.maxPendingInputBytes else {
            return false
        }
        if !self.inputSynced {
            self.heldKeys.append(contentsOf: bytes)
        } else {
            self.enqueueKeys(bytes, now: now)
            if predict, let confirmed = self.predictionBase {
                self.prediction.typed(bytes, endingAtByte: self.keyBytesQueued, on: confirmed, now: now)
            } else {
                self.prediction.reset()
            }
        }
        self.advance(now: now)
        return true
    }

    /// Changes how local echo prediction is used, also in the middle of a session.
    mutating func setPrediction(_ mode: MoshPrediction, now: UInt64) {
        self.notePauseIfAny(now: now)
        self.prediction.mode = mode
        self.advance(now: now)
    }

    mutating func resize(cols: Int, rows: Int, now: UInt64) {
        let cols = max(1, cols)
        let rows = max(1, rows)
        self.notePauseIfAny(now: now)
        guard !self.isClosing, cols != self.cols || rows != self.rows else { return }
        self.cols = cols
        self.rows = rows
        // Without a screen (resume), the size goes out once the repaint arrived.
        self.submitSizeIfDue(now: now)
        self.advance(now: now)
    }

    /// How long the next size waits for the repaint of the one before.
    private var sizeChangeWait: UInt64 {
        let byRoundTrip = self.rtt.srtt.map { UInt64(2 * $0) + 100 } ?? 0
        return min(self.config.sizeChangeWaitMax, max(self.config.sizeChangeWait, byRoundTrip))
    }

    /// Queues the wanted size unless it is the one queued last, or the repaint for that
    /// one is still awaited (rule S-14).
    private mutating func submitSizeIfDue(now: UInt64) {
        guard self.receiverSynced, !self.isClosing else { return }
        guard self.cols != self.submittedSize.cols || self.rows != self.submittedSize.rows else { return }
        if let since = self.sizeSubmittedAt, now < since + self.sizeChangeWait { return }
        self.submittedSize = (self.cols, self.rows)
        self.sizeSubmittedAt = now
        self.sizeCarriedBy = nil
        self.enqueue(.resize(cols: self.cols, rows: self.rows), now: now)
    }

    /// We hold a host state now that the server made when its newest input state was
    /// `inputState`. If it had the submitted size by then, that state is in this size
    /// (with a repaint, if the size changed): the next size may go out.
    private mutating func hostStateReached(madeAfterInput inputState: UInt64, now: UInt64) {
        guard self.sizeSubmittedAt != nil, let carried = self.sizeCarriedBy,
            inputState != TransportInstruction.shutdownNumber, inputState >= carried
        else { return }
        self.sizeSubmittedAt = nil
        self.sizeCarriedBy = nil
        self.submitSizeIfDue(now: now)
    }

    /// The local address changed (new socket): send right away so the server learns it,
    /// and send something it answers at once (``wake(now:)``).
    mutating func networkChanged(now: UInt64) {
        self.notePauseIfAny(now: now)
        self.wake(now: now)
        self.advance(now: now)
    }

    /// Whether an input at `now` comes so long after the tick this core asked for that
    /// the process cannot have been running in between.
    func isPause(now: UInt64) -> Bool {
        guard self.config.wakeHandling, !self.isFinished, let expected = self.expectedInputBy else { return false }
        return now > expected && now - expected >= self.config.pauseThreshold
    }

    /// The process was suspended and runs again (rule T-11). Every input checks for this
    /// by itself (``isPause(now:)``); the driver may call it first when it has deadlines of
    /// its own to move. Does nothing unless `now` is a pause.
    ///
    /// - Silence starts now: the time spent paused is not "no contact", and the report
    ///   comes after `Config.noContactAfterWake` without an answer.
    /// - Everything in ``wake(now:)``.
    mutating func resumedAfterPause(now: UInt64) {
        guard self.isPause(now: now) else { return }
        self.notePauseIfAny(now: now)
        self.advance(now: now)
    }

    private mutating func notePauseIfAny(now: UInt64) {
        guard self.isPause(now: now) else { return }
        // Not again for the same pause, also when nothing below leads to `advance`.
        self.expectedInputBy = now
        self.statistics.pausesDetected += 1
        if !self.contactLost {
            self.lastHeardAt = max(self.lastHeardAt, now)
            self.silenceLimit = min(self.config.noContactThreshold, self.config.noContactAfterWake)
        }
        self.lastWakeAt = now
        // A shutdown that was cut off gets its time again, so that the server still hears it.
        if self.shutdownDeadline != nil { self.shutdownDeadline = now + self.config.shutdownTimeout }
        // A resume handshake that was cut off starts over at once.
        if !self.receiverSynced, self.nextNudgeAt != nil { self.nextNudgeAt = now }
        // Guesses that waited for their verdict wait from now: the time asleep is not the server's.
        self.prediction.resumedAfterPause(now: now)
        self.wake(now: now)
    }

    /// After a pause or on a new network path: nothing we knew about timing holds, and we
    /// want to hear the server now rather than at its next heartbeat.
    ///
    /// - Send at once, and retransmit quickly until the server is heard.
    /// - Forget the round-trip estimate and the backoff.
    /// - Queue a wake probe: an input state that repeats the size the server already has.
    ///   Stock mosh-server answers a new input state that carries a user event within one
    ///   round trip (with the screen, if it changed meanwhile), while it leaves a
    ///   heartbeat or an empty state unanswered until its own next heartbeat, up to 3 s
    ///   later (rule S-15; after a long silence it answers one datagram of any kind, which
    ///   is easily wasted on a socket that is being replaced, rule S-16). A size it
    ///   already has changes nothing over there: no `SIGWINCH`, no repaint.
    private mutating func wake(now: UInt64) {
        guard !self.isFinished else { return }
        self.retransmitAttempts = 0
        self.sendImmediately = true
        guard self.config.wakeHandling else { return }
        self.rtt.reset()
        if self.hadContact { self.awaitingContactAfterWake = true }
        self.queueWakeProbe(now: now)
    }

    private mutating func queueWakeProbe(now: UInt64) {
        // Without a screen or without a known input base the resume handshake is at work,
        // and it sends size changes anyway. Before the first contact the first state does.
        guard self.hadContact, self.receiverSynced, self.inputSynced, !self.isClosing, !self.remoteClosed,
            self.submittedSize.cols > 0, self.sent.count < self.config.maxUnackedStates
        else { return }
        // One that has not left yet is enough.
        if case .resize(let cols, let rows)? = self.pending.last, cols == self.submittedSize.cols,
            rows == self.submittedSize.rows, self.pending.count > (self.sent.last?.actionCount ?? 0)
        {
            return
        }
        self.enqueue(.resize(cols: self.submittedSize.cols, rows: self.submittedSize.rows), now: now)
        self.firstUnsentAt = now >= self.config.collectInterval ? now - self.config.collectInterval : 0
        self.statistics.wakeProbesQueued += 1
    }

    /// Starts the shutdown handshake. Ends with `.closed`.
    mutating func beginShutdown(now: UInt64) {
        self.notePauseIfAny(now: now)
        guard !self.isFinished, self.shutdownDeadline == nil else { return }
        guard self.hadContact, !self.remoteClosed else {
            // Nobody to tell, or the server is already gone.
            self.finish(.closed(acknowledged: self.remoteClosed))
            return
        }
        self.shutdownDeadline = now + self.config.shutdownTimeout
        self.sendImmediately = true
        self.advance(now: now)
    }

    mutating func tick(now: UInt64) {
        self.notePauseIfAny(now: now)
        self.advance(now: now)
    }

    mutating func receive(_ datagram: [UInt8], now: UInt64) {
        guard !self.isFinished else { return }
        self.notePauseIfAny(now: now)
        guard let packet = try? self.codec.open(datagram, from: .toClient) else {
            self.statistics.datagramsRejected += 1
            return
        }
        let verdict = self.replay.accept(packet.sequence)
        guard verdict != .rejected else {
            self.statistics.datagramsRejected += 1
            return
        }
        self.statistics.datagramsReceived += 1
        self.lastHeardAt = now
        self.silenceLimit = self.config.noContactThreshold
        if self.awaitingContactAfterWake {
            self.awaitingContactAfterWake = false
            self.retransmitAttempts = 0
        }
        if !self.hadContact {
            self.hadContact = true
            self.output.events.append(.connected)
        }
        if self.contactLost {
            self.contactLost = false
            self.retransmitAttempts = 0
            self.output.events.append(.contactRestored)
        }
        if verdict == .newest {
            self.savedTimestamp = (packet.timestamp, now)
            if packet.timestampReply != MoshPacket.noTimestampReply {
                let sample = Self.timestamp(now) &- packet.timestampReply
                // The 16-bit clock wraps after 65 s; ignore implausible samples, and replies
                // to what we sent before a pause (a datagram that waited in the socket).
                let sentAfterWake = self.lastWakeAt.map { now >= $0 && UInt64(sample) <= now - $0 } ?? true
                if sample < 10_000, sentAfterWake { self.rtt.addSample(milliseconds: Double(sample)) }
            }
        }
        if let fragment = Fragment(decoding: packet.payload),
            let compressed = self.assembler.add(fragment)
        {
            if let raw = try? Zlib.decompress(compressed, maxOutput: self.config.maxInstructionBytes),
                let instruction = try? TransportInstruction(decoding: raw),
                instruction.protocolVersion == TransportInstruction.protocolVersion
            {
                self.handle(instruction, now: now)
            } else {
                self.statistics.datagramsRejected += 1
            }
        }
        self.advance(now: now)
    }

    // MARK: Outputs

    mutating func drain() -> Output {
        defer { self.output = Output() }
        return self.output
    }

    /// When ``tick(now:)`` has to run next; `nil` once the session is finished.
    func nextWakeup(now: UInt64) -> UInt64? {
        guard !self.isFinished else { return nil }
        var wakeup = self.sendDeadline(now: now)
        if self.hadContact, !self.contactLost {
            wakeup = min(wakeup, self.lastHeardAt + self.silenceLimit)
        }
        if let nudge = self.nextNudgeAt, !self.receiverSynced, self.mayNudge { wakeup = min(wakeup, nudge) }
        if let since = self.sizeSubmittedAt, self.receiverSynced,
            self.cols != self.submittedSize.cols || self.rows != self.submittedSize.rows
        {
            wakeup = min(wakeup, since + self.sizeChangeWait)
        }
        if let deadline = self.shutdownDeadline { wakeup = min(wakeup, deadline) }
        if !self.prediction.isIdle, let deadline = self.prediction.nextDeadline(retransmissionTimeout: self.rtt.rto) {
            wakeup = min(wakeup, max(deadline, now))
        }
        return wakeup
    }

    /// A snapshot for ``init(resuming:cols:rows:config:wallClockMilliseconds:now:random:)``.
    /// From now on this session never uses a sequence number at or above the snapshot's floor.
    mutating func snapshot(host: String, port: Int, key: [UInt8], createdAt: Date) -> MoshSessionSnapshot {
        let floor = min(DatagramCodec.maxSequence, self.nextSequence &+ Self.snapshotSequenceMargin)
        self.sequenceCeiling = min(self.sequenceCeiling, floor)
        return MoshSessionSnapshot(
            host: host,
            port: port,
            key: Data(key),
            sequenceFloor: floor,
            inputAckedState: self.inputAcked,
            hostState: self.hostState,
            cols: self.cols,
            rows: self.rows,
            createdAt: createdAt
        )
    }

    /// The next sequence number (for tests of the nonce rules).
    var sequenceForTesting: UInt64 { self.nextSequence }
    /// Test hook: jumps forward in the sequence space (never backward).
    mutating func skipSequencesForTesting(to sequence: UInt64) {
        precondition(sequence >= self.nextSequence)
        self.nextSequence = sequence
    }
    var hasContact: Bool { self.hadContact && !self.contactLost }
    /// Milliseconds since the last authentic datagram, or since the process woke up from a
    /// pause if that was later: time spent suspended is not silence.
    func silence(now: UInt64) -> UInt64 { now >= self.lastHeardAt ? now - self.lastHeardAt : 0 }

    // MARK: Instruction handling

    private mutating func handle(_ instruction: TransportInstruction, now: UInt64) {
        self.processAck(instruction.ackNumber, now: now)
        guard !self.isFinished else { return }

        if instruction.newNumber == TransportInstruction.shutdownNumber {
            // The final diff still applies if we hold its base.
            if self.receiverSynced, instruction.oldNumber == self.hostState, !self.remoteClosed,
                let message = try? HostMessage(decoding: instruction.diff)
            {
                self.retractOverlay()
                self.deliver(message)
            }
            if !self.remoteClosed {
                self.remoteClosed = true
                self.output.events.append(.remoteClosed)
            }
            // Answer every copy, so the server can exit even if an answer gets lost.
            self.sendImmediately = true
            return
        }

        guard self.receiverSynced else {
            self.handleWhileWithoutScreen(instruction, now: now)
            return
        }
        if instruction.newNumber <= self.hostState {
            // A retransmission: our acknowledgement may have been lost.
            if instruction.newNumber == self.hostState { self.requestRepeatAck(now: now) }
            return
        }
        guard let message = try? HostMessage(decoding: instruction.diff) else {
            self.statistics.datagramsRejected += 1
            return
        }
        let resizes = message.operations.contains { operation in
            if case .resize = operation { return true }
            return false
        }
        self.releaseScreens(below: instruction.throwawayNumber)
        // The rule other clients get wrong: a diff only applies to the state it was made from.
        let direct = instruction.oldNumber == self.hostState || (resizes && self.isResumeRepaint(instruction, message))
        // Our copy of the new state, when we hold a copy of the diff's base. A repaint
        // that the terminal takes as it is needs none: the model starts over with it.
        var screen = self.screen(after: message, from: instruction.oldNumber, orFromNothing: direct)
        if direct {
            // With guesses on screen the terminal does not show the diff's base: they come
            // off first, and go back on over the new state (`refreshPrediction`). A frame
            // without terminal bytes changes nothing the guesses lie on.
            if resizes || message.operations.contains(where: { if case .hostBytes = $0 { true } else { false } }) {
                self.retractOverlay(emit: !resizes)
            }
            self.deliver(message)
            if resizes {
                // A repaint in another size: nothing before it can be continued.
                self.passedStates = []
                self.fedLog = []
                self.resumeRepaintBase = nil
            } else {
                for case .hostBytes(let bytes) in message.operations { self.fedLog.append(contentsOf: bytes) }
            }
            self.statistics.hostStatesApplied += 1
        } else if !resizes, let rest = self.continuation(of: message, from: instruction.oldNumber) {
            // The server made this diff before it knew what we hold, from a state the
            // terminal went through. Its bytes turn that state into the new one; the
            // terminal already got their beginning, byte for byte, so the rest finishes
            // the job (rule S-13). Typical: the echo of the next key, or the echo
            // acknowledgement that follows an echo, built on the last acknowledged state.
            if !rest.isEmpty { self.retractOverlay() }
            self.output.hostBytes.append(contentsOf: rest)
            self.fedLog.append(contentsOf: rest)
            if screen == nil, var shown = self.heldScreen(self.hostState)?.screen, shown.apply(Array(rest)) {
                // The base is no longer held, but the terminal's own state plus the rest is.
                screen = shown
            }
            self.statistics.hostDiffsContinued += 1
            if rest.isEmpty {
                self.statistics.hostStatesAdopted += 1
            } else {
                self.statistics.hostStatesApplied += 1
            }
        } else if let screen, let shown = self.heldScreen(self.hostState) {
            // Made from a state we hold a copy of, which is not what the terminal shows
            // (the server had not heard of the newer one yet). Our copy of the new state is
            // exact, and the terminal gets our own diff from what it shows (rule S-17).
            // With a new size that is a repaint, like the server's.
            self.retractOverlay(emit: !resizes)
            var ours = HostScreenDiff.checked(from: shown.screen, to: screen, repaint: resizes)
            if !ours.exact {
                // Never seen. Should the differ be wrong about some pair of screens, a
                // repaint of the new one is what cannot be.
                self.statistics.hostDiffsRepainted += 1
                ours = HostScreenDiff.checked(from: shown.screen, to: screen, repaint: true)
            }
            self.output.hostBytes.append(contentsOf: ours.bytes)
            // Nothing before this can be continued byte for byte (rule S-13).
            self.passedStates = []
            self.fedLog = []
            if resizes { self.resumeRepaintBase = nil }
            self.statistics.hostDiffsRebased += 1
            self.statistics.hostStatesApplied += 1
            if let base = self.heldScreens.firstIndex(where: { $0.number == instruction.oldNumber }) {
                self.statistics.maxBaseLag = max(self.statistics.maxBaseLag, self.heldScreens.count - 1 - base)
            }
        } else {
            self.statistics.hostDiffsWithUnknownBase += 1
            self.requestRepeatAck(now: now)
            return
        }
        self.hold(screen, as: instruction.newNumber, after: message, from: instruction.oldNumber)
        self.hostState = instruction.newNumber
        self.rememberHostState()
        self.hostStateReached(madeAfterInput: instruction.ackNumber, now: now)
        self.requestAck(by: now + self.config.ackDelay)
        if resizes {
            self.prediction.reset()
        } else if let held = self.heldScreen(self.hostState), self.predictionBase != nil {
            self.prediction.hostStateArrived(held.screen, echoAck: held.echoAck, now: now)
        }
    }

    // MARK: Prediction (ADR 0020)

    /// Our copy of the host state the terminal shows, when guesses can be made on it:
    /// the model is on, the session is in its normal course, and the screen has the size
    /// the terminal has (between a size change and its repaint it has not).
    private var predictionBase: HostScreen? {
        guard self.prediction.mode != .never, self.receiverSynced, self.inputSynced, !self.isClosing, !self.remoteClosed,
            let screen = self.heldScreen(self.hostState)?.screen, screen.cols == self.cols, screen.rows == self.rows
        else { return nil }
        return screen
    }

    /// Takes the guesses off the terminal: afterwards it shows the host state again, and
    /// bytes made for that state fit. Without `emit` nothing is sent (a repaint follows).
    private mutating func retractOverlay(emit: Bool = true) {
        guard let overlay = self.overlay else { return }
        self.overlay = nil
        guard emit, let confirmed = self.heldScreen(self.hostState)?.screen else { return }
        self.feedDifference(from: overlay, to: confirmed)
    }

    private mutating func feedDifference(from old: HostScreen, to new: HostScreen) {
        var ours = HostScreenDiff.checked(from: old, to: new)
        if !ours.exact {
            // As for a rebased frame: never seen, and then a repaint is what cannot be wrong.
            self.statistics.hostDiffsRepainted += 1
            ours = HostScreenDiff.checked(from: old, to: new, repaint: true)
        }
        guard !ours.bytes.isEmpty else { return }
        self.output.hostBytes.append(contentsOf: ours.bytes)
        self.statistics.predictionUpdates += 1
    }

    /// Brings the terminal to what it should show now: the host state with the guesses
    /// that are visible at this moment. Drawing a guess, changing it and taking it back
    /// are all the difference between two screens (`HostScreenDiff`).
    private mutating func refreshPrediction(now: UInt64) {
        defer { self.statistics.prediction = self.prediction.statistics }
        if self.prediction.isIdle, self.overlay == nil { return }
        guard let confirmed = self.predictionBase else {
            self.prediction.reset()
            self.retractOverlay()
            return
        }
        self.prediction.tick(
            smoothedRoundTrip: self.rtt.srtt, retransmissionTimeout: self.rtt.rto, on: confirmed, now: now)
        let target = self.prediction.display(on: confirmed, now: now)
        let shown = self.overlay ?? confirmed
        let wanted = target ?? confirmed
        if shown != wanted { self.feedDifference(from: shown, to: wanted) }
        self.overlay = target
    }

    /// What the terminal shows: the host state with the visible guesses. For tests.
    var displayedScreen: HostScreen? { self.overlay ?? self.confirmedScreen }

    // MARK: Held screens (ADR 0019)

    private func heldScreen(_ number: UInt64) -> HeldScreen? {
        // Newest first: that is where the lookups land.
        self.heldScreens.last { $0.number == number }
    }

    /// Our copy of the state `message` leads to from state `base`: `nil` when we hold no
    /// copy of `base`, or the diff holds something the model does not know. A diff with a
    /// size change repaints everything (rule S-9): with `orFromNothing` it needs no copy
    /// of its base (titles and the clipboard, which a repaint does not repeat, are then
    /// unknown and left alone).
    private mutating func screen(after message: HostMessage, from base: UInt64, orFromNothing: Bool) -> HostScreen? {
        guard self.config.screenModel else { return nil }
        var size: (cols: Int, rows: Int)?
        var bytes: [UInt8] = []
        for operation in message.operations {
            switch operation {
            case .resize(let cols, let rows): size = (cols, rows)
            case .hostBytes(let part): bytes.append(contentsOf: part)
            case .echoAck: break
            }
        }
        var screen: HostScreen
        if let size {
            guard HostScreen.isModelled(cols: size.cols, rows: size.rows) else { return nil }
            if let held = self.heldScreen(base) {
                screen = held.screen.resized(cols: size.cols, rows: size.rows)
            } else if orFromNothing {
                screen = HostScreen(cols: size.cols, rows: size.rows)
            } else {
                return nil
            }
        } else if let held = self.heldScreen(base) {
            screen = held.screen
        } else {
            return nil
        }
        guard screen.apply(bytes) else {
            self.statistics.hostDiffsNotModelled += 1
            return nil
        }
        return screen
    }

    /// The terminal is in state `number` now. Keeps our copy of it, or, without one, drops
    /// the others: a model that does not know what the terminal shows is of no use.
    private mutating func hold(_ screen: HostScreen?, as number: UInt64, after message: HostMessage, from base: UInt64) {
        guard self.config.screenModel else { return }
        guard let screen else {
            self.heldScreens = []
            return
        }
        var echoAck = self.heldScreen(base)?.echoAck
        for case .echoAck(let value) in message.operations { echoAck = value }
        self.heldScreens.removeAll { $0.number >= number }
        self.heldScreens.append(HeldScreen(number: number, screen: screen, echoAck: echoAck))
        let cells = max(1, screen.cols * screen.rows)
        let limit = max(2, min(self.config.maxHeldScreens, self.config.maxHeldCells / cells))
        if self.heldScreens.count > limit { self.heldScreens.removeFirst(self.heldScreens.count - limit) }
        self.statistics.maxHeldScreens = max(self.statistics.maxHeldScreens, self.heldScreens.count)
    }

    /// The server will not build on a state below `number` again (rule S-18): its
    /// instructions name the newest state it saw us acknowledge. What the terminal shows
    /// is kept in any case.
    private mutating func releaseScreens(below number: UInt64) {
        guard let first = self.heldScreens.first, first.number < number, first.number != self.hostState else { return }
        self.heldScreens.removeAll { $0.number < number && $0.number != self.hostState }
    }

    // MARK: What prediction works from (`docs/mosh.md`, "Prediction")

    /// Our copy of the newest host state, which is the one the terminal shows (under any
    /// guesses); `nil` while the model is off.
    var confirmedScreen: HostScreen? { self.heldScreen(self.hostState)?.screen }
    /// The newest input state the remote program had seen when the server made the host
    /// state we hold: keystrokes up to it have had their effect on ``confirmedScreen``.
    var echoAcknowledged: UInt64? { self.heldScreen(self.hostState)?.echoAck }
    /// The number the next new input state will get: what a keystroke typed now is sent as.
    var upcomingInputState: UInt64 { self.nextStateNumber }
    var heldScreenCount: Int { self.heldScreens.count }

    /// The second half of the resume handshake: the repaint for the wanted size, built on
    /// the state we adopted from the repaint for the nudge size. A size-changing diff
    /// repaints everything whatever its base held (rule S-9, which the whole resume rests
    /// on), and nothing but the nudge-size screen, which is never shown, lies between that
    /// state and this diff. So it is good although a frame in between (typically the echo
    /// acknowledgement of the nudge, 50 ms after it) moved our state number on; without
    /// this the repaint was dropped and came again with the server's retransmission,
    /// about 250 ms later (measured, `docs/mosh.md` "Waking up").
    private func isResumeRepaint(_ instruction: TransportInstruction, _ message: HostMessage) -> Bool {
        guard let base = self.resumeRepaintBase, instruction.oldNumber == base else { return false }
        var size: (cols: Int, rows: Int)?
        for case .resize(let cols, let rows) in message.operations { size = (cols, rows) }
        return size.map { $0.cols == self.cols && $0.rows == self.rows } ?? false
    }

    /// At most this many earlier states, and this many bytes fed since the oldest of them,
    /// are remembered for rule S-13.
    private static let maxPassedStates = 32
    private static let maxFedLogBytes = 256 * 1024

    /// The part of `message`'s terminal bytes that the terminal has not had yet, when the
    /// diff starts at the earlier state `base` and begins with everything fed since then.
    private func continuation(of message: HostMessage, from base: UInt64) -> ArraySlice<UInt8>? {
        guard let passed = self.passedStates.last(where: { $0.number == base }) else { return nil }
        var bytes: [UInt8] = []
        for case .hostBytes(let part) in message.operations { bytes.append(contentsOf: part) }
        let fed = self.fedLog[passed.offset...]
        guard bytes.count >= fed.count, bytes.starts(with: fed) else { return nil }
        return bytes[fed.count...]
    }

    /// Records that the terminal is in `hostState` now, and forgets what is too old.
    private mutating func rememberHostState() {
        self.passedStates.append((self.hostState, self.fedLog.count))
        while self.passedStates.count > Self.maxPassedStates
            || (self.passedStates.count > 1 && self.fedLog.count - self.passedStates[0].offset > Self.maxFedLogBytes)
        {
            self.passedStates.removeFirst()
        }
        let unused = self.passedStates[0].offset
        if unused > 0 {
            self.fedLog.removeFirst(unused)
            for index in self.passedStates.indices { self.passedStates[index].offset -= unused }
        }
    }

    /// After a resume we hold no screen, so no diff has a usable base. A diff that changes the
    /// terminal size repaints everything (rule S-9), and our resize nudge provokes one. Only
    /// diffs made after the server saw this process's input count: older ones may be stale.
    private mutating func handleWhileWithoutScreen(_ instruction: TransportInstruction, now: UInt64) {
        guard instruction.ackNumber >= self.firstOwnStateNumber,
            instruction.ackNumber != TransportInstruction.shutdownNumber,
            instruction.newNumber > self.hostState,
            let message = try? HostMessage(decoding: instruction.diff)
        else { return }
        var size: (cols: Int, rows: Int)?
        for case .resize(let cols, let rows) in message.operations { size = (cols, rows) }
        guard let size else { return }

        self.hold(
            self.screen(after: message, from: instruction.oldNumber, orFromNothing: true), as: instruction.newNumber,
            after: message, from: instruction.oldNumber)
        self.hostState = instruction.newNumber
        self.passedStates = []
        self.fedLog = []
        self.rememberHostState()
        self.receiverSynced = true
        self.nextNudgeAt = nil
        self.statistics.hostStatesApplied += 1
        if size.cols == self.cols, size.rows == self.rows {
            self.deliver(message)
            self.submittedSize = (self.cols, self.rows)
            self.sizeSubmittedAt = nil
            self.sizeCarriedBy = nil
        } else {
            // A repaint for the nudge size: hold the state, show nothing, and ask for the
            // real size. That diff has our state as its base and repaints again.
            self.enqueue(.resize(cols: self.cols, rows: self.rows), now: now)
            self.submittedSize = (self.cols, self.rows)
            self.sizeSubmittedAt = now
            self.sizeCarriedBy = nil
            self.resumeRepaintBase = instruction.newNumber
        }
        self.requestAck(by: now + self.config.ackDelay)
    }

    private mutating func deliver(_ message: HostMessage) {
        for case .hostBytes(let bytes) in message.operations {
            self.output.hostBytes.append(contentsOf: bytes)
        }
    }

    private mutating func processAck(_ ack: UInt64, now: UInt64) {
        if ack == TransportInstruction.shutdownNumber {
            if self.shutdownDeadline != nil { self.finish(.closed(acknowledged: true)) }
            return
        }
        if ack == self.inputAcked {
            self.markInputSynced(now: now)
        } else if ack > self.inputAcked {
            if let index = self.sent.firstIndex(where: { $0.number == ack }) {
                // The first word after a resume, naming our first state's number: that may
                // be a state of the process before us (rule P-6).
                let doubtful = self.resumed && !self.inputSynced
                let count = self.sent[index].actionCount
                for action in self.pending.prefix(count) {
                    self.pendingBytes -= Self.size(of: action)
                    if case .keys(let keys) = action { self.keyBytesAcked += UInt64(keys.count) }
                }
                self.pending.removeFirst(count)
                self.sent.removeFirst(index + 1)
                for i in self.sent.indices { self.sent[i].actionCount -= count }
                self.inputAcked = ack
                self.retransmitAttempts = 0
                if self.pending.isEmpty { self.firstUnsentAt = nil }
                self.markInputSynced(now: now)
                self.prediction.serverHolds(ack, now: now)
                if doubtful, !self.receiverSynced, self.nextNudgeAt != nil {
                    self.nextNudgeAt = now + self.config.resumeDoubtInterval
                }
            } else if self.resumed {
                // The server holds a state this process never sent (the snapshot was stale):
                // build on that one. Nothing we sent so far was applied on top of it.
                self.inputAcked = ack
                self.sent.removeAll()
                self.prediction.forgetSentStates()
                self.retransmitAttempts = 0
                if !self.pending.isEmpty { self.firstUnsentAt = self.firstUnsentAt ?? now }
                self.markInputSynced(now: now)
            }
            // Otherwise: an acknowledgement for a state we never sent. Ignore it.
        }
    }

    private mutating func markInputSynced(now: UInt64) {
        guard !self.inputSynced else { return }
        self.inputSynced = true
        if !self.heldKeys.isEmpty {
            let keys = self.heldKeys
            self.heldKeys = []
            self.enqueueKeys(keys, now: now)
        }
    }

    // MARK: Sender

    private var isClosing: Bool { self.isFinished || self.shutdownDeadline != nil }

    private static func size(of action: UserAction) -> Int {
        switch action {
        case .keys(let bytes): return bytes.count
        case .resize: return 8
        }
    }

    private static let maxKeysPerAction = 1024

    private mutating func enqueueKeys(_ bytes: [UInt8], now: UInt64) {
        self.keyBytesQueued += UInt64(bytes.count)
        var rest = bytes[...]
        // Extend the newest action if no sent state covers it yet.
        if case .keys(var last)? = self.pending.last, self.pending.count > (self.sent.last?.actionCount ?? 0),
            last.count < Self.maxKeysPerAction
        {
            let take = rest.prefix(Self.maxKeysPerAction - last.count)
            last.append(contentsOf: take)
            self.pending[self.pending.count - 1] = .keys(last)
            self.pendingBytes += take.count
            rest = rest.dropFirst(take.count)
            self.firstUnsentAt = self.firstUnsentAt ?? now
        }
        while !rest.isEmpty {
            let take = rest.prefix(Self.maxKeysPerAction)
            self.enqueue(.keys(Array(take)), now: now)
            rest = rest.dropFirst(take.count)
        }
    }

    private mutating func enqueue(_ action: UserAction, now: UInt64) {
        self.pending.append(action)
        self.pendingBytes += Self.size(of: action)
        self.firstUnsentAt = self.firstUnsentAt ?? now
    }

    /// How many of `pending` the next state may cover.
    private var windowActionCount: Int {
        var bytes = 0
        var count = 0
        for action in self.pending {
            bytes += Self.size(of: action)
            if count > 0, bytes > self.config.inputWindowBytes { break }
            count += 1
        }
        return count
    }

    private var hasUnsentData: Bool {
        // A resumed process builds one state only until it knows what the server holds.
        (self.inputSynced || self.sent.isEmpty) && self.sent.count < self.config.maxUnackedStates
            && self.windowActionCount > (self.sent.last?.actionCount ?? 0)
    }

    private var retransmitInterval: UInt64 {
        let shift = UInt64(min(self.retransmitAttempts, 6))
        let first =
            self.awaitingContactAfterWake ? min(self.rtt.rto, self.config.wakeRetransmitInterval) : self.rtt.rto
        return min(first << shift, self.config.heartbeatInterval)
    }

    /// When the next datagram is due.
    private func sendDeadline(now: UInt64) -> UInt64 {
        if self.sendImmediately { return now }
        guard let lastSendAt = self.lastSendAt else { return now }
        if self.shutdownDeadline != nil { return lastSendAt + self.config.shutdownResendInterval }
        var deadline = lastSendAt + self.config.heartbeatInterval
        if self.hasUnsentData {
            let collected = (self.firstUnsentAt ?? now) + self.config.collectInterval
            let spaced = self.lastDataSendAt.map { $0 + self.rtt.sendInterval } ?? 0
            deadline = min(deadline, max(collected, spaced))
        }
        if !self.sent.isEmpty {
            deadline = min(deadline, lastSendAt + self.retransmitInterval)
        }
        if let ack = self.ackDeadline { deadline = min(deadline, ack) }
        return deadline
    }

    private mutating func requestAck(by deadline: UInt64) {
        self.ackDeadline = min(self.ackDeadline ?? deadline, deadline)
    }

    private mutating func requestRepeatAck(now: UInt64) {
        self.requestAck(by: max(now, (self.lastSendAt ?? 0) + self.config.repeatAckInterval))
    }

    /// The first nudge goes out with the first state; the following ones wait until the
    /// server's input state is known (they could not be sent before).
    private var mayNudge: Bool { self.inputSynced || self.nudgeCount == 0 }

    /// Runs everything that is due at `now`.
    private mutating func advance(now: UInt64) {
        guard !self.isFinished else { return }
        if self.hadContact, !self.contactLost, now >= self.lastHeardAt + self.silenceLimit {
            self.contactLost = true
            self.output.events.append(.contactLost)
        }
        if let deadline = self.shutdownDeadline, now >= deadline {
            self.finish(.closed(acknowledged: false))
            return
        }
        if !self.receiverSynced, self.mayNudge, let nudge = self.nextNudgeAt, now >= nudge,
            self.shutdownDeadline == nil
        {
            // Alternate between two sizes that both differ from the wanted one: at least
            // every second nudge changes the server's size and so forces a repaint.
            let size = (cols: self.cols + self.nudgeCount % 2, rows: self.rows + 1)
            self.nudgeCount += 1
            self.enqueue(.resize(cols: size.cols, rows: size.rows), now: now)
            self.firstUnsentAt = now >= self.config.collectInterval ? now - self.config.collectInterval : 0
            self.nextNudgeAt = now + self.config.resumeNudgeInterval
            self.sendImmediately = true
        }
        self.submitSizeIfDue(now: now)
        if now >= self.sendDeadline(now: now) {
            self.send(now: now)
        }
        self.refreshPrediction(now: now)
        self.expectedInputBy = self.isFinished ? nil : self.nextWakeup(now: now)
    }

    private mutating func send(now: UInt64) {
        var instruction = TransportInstruction()
        instruction.oldNumber = self.inputAcked
        instruction.throwawayNumber = self.inputAcked
        instruction.ackNumber = self.remoteClosed ? TransportInstruction.shutdownNumber : self.hostState

        var actionCount = self.sent.last?.actionCount ?? 0
        if self.shutdownDeadline != nil {
            instruction.newNumber = TransportInstruction.shutdownNumber
            actionCount = self.windowActionCount
        } else if self.hasUnsentData {
            actionCount = self.windowActionCount
            let number = self.nextStateNumber
            self.nextStateNumber = max(number + 1, self.stateNumberFloor)
            self.sent.append((number, actionCount))
            instruction.newNumber = number
            self.retransmitAttempts = 0
            self.firstUnsentAt = self.pending.count > actionCount ? now : nil
            // Typing is what the send interval paces. A state that only carries sizes
            // (a size change, a wake probe) does not hold back the next keystroke.
            let carriesKeys = self.pending[(self.sent.dropLast().last?.actionCount ?? 0)..<actionCount].contains {
                if case .keys = $0 { return true }
                return false
            }
            if carriesKeys {
                self.lastDataSendAt = now
                var covered = self.keyBytesAcked
                for case .keys(let keys) in self.pending.prefix(actionCount) { covered += UInt64(keys.count) }
                self.prediction.stateSent(number, upToByte: covered)
            }
            if self.sizeSubmittedAt != nil, self.sizeCarriedBy == nil, actionCount == self.pending.count {
                self.sizeCarriedBy = number
            }
        } else {
            // Nothing new: repeat the newest state (or a no-op when all is acknowledged).
            instruction.newNumber = self.sent.last?.number ?? self.inputAcked
            if !self.sent.isEmpty { self.retransmitAttempts += 1 }
        }
        if actionCount > 0 {
            instruction.diff = UserMessage(actions: Array(self.pending.prefix(actionCount))).encoded()
        }
        if self.config.chaffMax > 0 {
            let length = Int.random(in: 0...self.config.chaffMax, using: &self.random)
            instruction.chaff = (0..<length).map { _ in UInt8.random(in: 0...255, using: &self.random) }
        }

        let compressed = Zlib.compress(instruction.encoded())
        let maxContents = max(64, self.config.maxDatagramSize - DatagramCodec.overhead - Fragment.headerSize)
        guard let fragments = Fragment.split(compressed, id: self.nextFragmentID, maxContents: maxContents) else {
            return
        }
        self.nextFragmentID += 1

        for fragment in fragments {
            // Hard stop: never reach a sequence number that a snapshot handed to a successor,
            // and never wrap the 63-bit space.
            guard self.nextSequence < self.sequenceCeiling else {
                self.finish(.failed(.sequenceExhausted))
                return
            }
            var reply = MoshPacket.noTimestampReply
            if let saved = self.savedTimestamp {
                let held = now >= saved.receivedAt ? now - saved.receivedAt : 0
                if held <= 1000 {
                    reply = saved.value &+ UInt16(held)
                    if reply == MoshPacket.noTimestampReply { reply &-= 1 }
                }
                self.savedTimestamp = nil
            }
            let packet = MoshPacket(
                sequence: self.nextSequence,
                timestamp: Self.timestamp(now),
                timestampReply: reply,
                payload: fragment.encoded()
            )
            self.nextSequence += 1
            guard let datagram = try? self.codec.seal(direction: .toServer, packet: packet) else {
                self.finish(.failed(.sequenceExhausted))
                return
            }
            self.output.datagrams.append(datagram)
            self.statistics.datagramsSent += 1
        }
        self.lastSendAt = now
        self.sendImmediately = false
        self.ackDeadline = nil
    }

    private mutating func finish(_ event: Event) {
        guard !self.isFinished else { return }
        self.isFinished = true
        self.output.events.append(event)
    }

    static func timestamp(_ now: UInt64) -> UInt16 {
        UInt16(truncatingIfNeeded: now)
    }
}
