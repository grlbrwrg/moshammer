import Transport

/// When and how often a lost session is reconnected.
public struct ReconnectPolicy: Equatable, Sendable {
    /// The pause before attempt 1, 2, 3, …; the last entry repeats.
    public var delays: [Duration]
    /// After this many failed attempts in a row the session waits for the user.
    public var maxAttempts: Int
    /// A connection that held this long counts as good: the next loss starts again at
    /// attempt 1. A shorter one continues the count, so a session that connects and drops
    /// at once (a startup command that dies immediately) cannot loop forever.
    public var stableAfter: Duration
    /// How long a liveness probe may take.
    public var probeTimeout: Duration
    /// After the app was suspended at least this long, a connected session does not wait
    /// for its probe: a new connection is started at once and races the probe of the old
    /// one (`Effect.preconnect(after: .zero)`). `nil`: never race; probe, then reconnect.
    ///
    /// 20 s: below that, the connection has almost always survived (NAT tables keep idle
    /// TCP flows for minutes to hours, RFC 5382 asks for two hours; servers that drop
    /// silent clients give them a multiple of their `ClientAliveInterval`, and our
    /// keepalive runs every 30 s), so the probe alone answers within a round trip. Above it,
    /// the phone usually comes back to a connection that died silently (`docs/decisions/0010`,
    /// change of 2026-11-11).
    public var raceAfterPause: Duration?
    /// After a shorter pause (and after a probe that is still unanswered this long), the new
    /// connection is started anyway: a live connection answers within a round trip.
    public var preconnectDelay: Duration

    public init(
        delays: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(20), .seconds(30)],
        maxAttempts: Int = 10, stableAfter: Duration = .seconds(10), probeTimeout: Duration = .seconds(3),
        raceAfterPause: Duration? = .seconds(20), preconnectDelay: Duration = .milliseconds(500)
    ) {
        self.delays = delays
        self.maxAttempts = maxAttempts
        self.stableAfter = stableAfter
        self.probeTimeout = probeTimeout
        self.raceAfterPause = raceAfterPause
        self.preconnectDelay = preconnectDelay
    }

    /// The behaviour before the change of 2026-11-11: probe (3 s), then reconnect; no
    /// race. For comparisons (the wake-latency benchmark).
    public static let probeThenReconnect = ReconnectPolicy(raceAfterPause: nil)

    /// The pause before attempt `number` (from 1).
    public func delay(beforeAttempt number: Int) -> Duration {
        guard !delays.isEmpty else { return .zero }
        return delays[min(max(number, 1), delays.count) - 1]
    }
}

/// How a kind of transport comes back after the app was suspended or the network changed.
/// The extension point for Mosh (M6): `SSHTransport` reconnects, `MoshTransport` resumes.
public enum ResumeStrategy: Equatable, Sendable {
    /// The connection is gone: build a new transport and run the startup command again
    /// (SSH; Zellij re-attaches). Driven by `ReconnectMachine`.
    case reconnect
    /// The remote session survives without us: keep the transport (or rebuild it from a
    /// stored snapshot) and continue where it left off (Mosh). The session's machine is not
    /// asked to reconnect; the transport is told about network changes instead
    /// (`ResumableTransport.rebind()`, see `SessionRuntime`). Only when the remote session
    /// itself is over does the machine hear about it (`remoteSessionEnded`).
    case resumeInPlace
}

/// Why a session waits for the user.
public enum SessionAttention: Equatable, Sendable {
    /// The server wants a password we do not have, or rejected the one we had.
    case authentication
    /// The host presented a different key than the stored one. Never retried.
    case hostKeyMismatch
    /// The host key is unknown or was declined; the user has to look at it.
    case hostKeyUnconfirmed
    /// Too many attempts in a row failed.
    case gaveUp(message: String)
    /// Not worth retrying without a change (settings, key, protocol), or the very first
    /// connection of the session failed.
    case failed(message: String)
}

/// Where a session is in its life.
public enum SessionPhase: Equatable, Sendable {
    /// Not started, or closed by the user.
    case idle
    /// The first connection, or one the user asked for. Prompts may be shown.
    case connecting
    case connected
    /// An automatic attempt is running. No prompts.
    case reconnecting(attempt: Int)
    /// Waiting for the next automatic attempt.
    case waiting(nextAttempt: Int, until: ContinuousClock.Instant)
    /// No network: attempts are paused until there is one.
    case offline
    case needsUser(SessionAttention)
    /// The remote program ended by itself. Not reconnected.
    case ended(exitStatus: Int)
    /// A session that lives on the server without us (Mosh) is over there: its program
    /// ended (no exit status is known), or its server is gone and there is no startup
    /// command that would pick up again. Not reconnected.
    case remoteEnded(RemoteSessionEnd)
}

/// The five states the switcher shows as a coloured dot with a word.
public enum SessionIndicator: String, Equatable, Sendable {
    case connecting
    case connected
    case reconnecting
    case disconnected
    case failed
}

/// The reconnect rules of one session, without any I/O: the app feeds it transport states,
/// lifecycle and network events with the current time and performs the effects it returns.
///
/// ```
/// start ─▶ connecting ─▶ connected ──lost──▶ reconnecting ─▶ connected
///              │             │                 │   ▲
///              │             │ exit status     ▼   │ timer / network back / foreground
///              ▼             ▼               waiting ◀──▶ offline (no network)
///          needsUser       ended               │
///        (first failure)                       └─ too many attempts, auth, host key ─▶ needsUser
/// ```
///
/// Rules:
/// - A session that was connected and lost its connection (network error, keepalive
///   timeout, a failed liveness probe, the remote program gone without an exit status) is
///   reconnected automatically: at once, then after the policy's delays.
/// - The remote program ending with an exit status (shell `exit`, Zellij detach or quit) is
///   the end of the session: `ended`, never reconnected automatically.
/// - Authentication and host key problems are never retried automatically.
/// - The first connection of a session is not retried either: a new profile with a wrong
///   port should say so, not spin.
/// - Automatic attempts never show prompts (`ConnectMode.automatic`): a missing password
///   ends in `needsUser(.authentication)`. So nothing can ask for a secret while the app
///   lock covers the app; only a user action (`userRetry`) starts an interactive attempt.
/// - Without a network, attempts pause (`offline`) and resume when the path is usable.
/// - While the app is in the background nothing is attempted; losses are remembered and
///   handled on return, when `foregrounded` also probes sessions that still look connected.
public struct ReconnectMachine: Sendable {
    public enum ConnectMode: Equatable, Sendable {
        /// The session's first connection. Prompts allowed.
        case initial
        /// An automatic reconnect. No prompts.
        case automatic
        /// The user asked (Retry, Reopen, "Authentication needed"). Prompts allowed.
        case user
    }

    public enum Effect: Equatable, Sendable {
        /// Drop the current transport (if any), build a new one and connect it.
        case connect(ConnectMode)
        /// Check the connected transport and report with `probeFinished`.
        case probe(timeout: Duration)
        /// Comes with `probe`: if the probe has not answered after this long, start a new
        /// connection on speculation, signed in but without its session (no pty, no startup
        /// command), so that a `connect(.automatic)` that follows a failed probe can take it
        /// over instead of starting from scratch. A new connection that is ready while the
        /// probe still has not answered counts as a failed probe (`probeFinished(alive:
        /// false)`); a probe that answers throws the new connection away. Only for
        /// transports that can sign in without starting a session (SSH).
        case preconnect(after: Duration)
        /// Call `timerFired` after this long. Replaces an earlier schedule.
        case schedule(Duration)
        case cancelSchedule
        /// Stop listening to the current transport and close it: it is dead or unwanted.
        case closeTransport
    }

    /// A one-off remark for the state chip.
    public enum Notice: Equatable, Sendable {
        /// A session without a startup command was reconnected: the old shell is gone.
        case newShell
    }

    public private(set) var phase = SessionPhase.idle
    public private(set) var notice: Notice?
    public let policy: ReconnectPolicy
    /// The session runs a startup command (Zellij), so a reconnect resumes it.
    public let resumesRemoteSession: Bool

    /// The session was connected at least once (or is restored from an earlier run), so
    /// connection problems are retried.
    private var everConnected: Bool
    /// The session is being brought back from an earlier run of the app and has not been
    /// connected in this one yet.
    public private(set) var isRestored: Bool
    /// Failed or running attempts in the current streak.
    private var attempt = 0
    private var connectedAt: ContinuousClock.Instant?
    private var networkSatisfied = true
    private var suspended = false
    private var newShellNoticeGiven = false

    /// - Parameters:
    ///   - resumesRemoteSession: the session has a startup command that picks up where it
    ///     left off (`zellij attach`). Without one, a reconnect is a fresh shell.
    ///   - restored: the session existed in an earlier run of the app and is being brought
    ///     back, so it is treated like a lost connection rather than a first one.
    public init(policy: ReconnectPolicy = ReconnectPolicy(), resumesRemoteSession: Bool, restored: Bool = false) {
        self.policy = policy
        self.resumesRemoteSession = resumesRemoteSession
        everConnected = restored
        isRestored = restored
    }

    // MARK: User

    /// Starts the session. Only from `idle`.
    public mutating func start(now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .idle else { return [] }
        if everConnected {
            // Restored from an earlier run: no prompts, and retried like a lost connection.
            return beginAttempt(1, now: now)
        }
        phase = .connecting
        return [.connect(.initial)]
    }

    /// Retry / Reopen / "Authentication needed": one interactive attempt, now.
    public mutating func userRetry(now: ContinuousClock.Instant) -> [Effect] {
        switch phase {
        case .connecting, .connected, .reconnecting:
            return []
        case .idle, .waiting, .offline, .needsUser, .ended, .remoteEnded:
            attempt = 0
            connectedAt = nil
            phase = .connecting
            return [.cancelSchedule, .connect(.user)]
        }
    }

    /// The user wants a new connection whatever the phase, also while connected: "Retry
    /// Mosh" on a session that fell back to SSH, "New session" on a Mosh session whose
    /// server stays silent. Replaces the current transport.
    public mutating func userRestart(now: ContinuousClock.Instant) -> [Effect] {
        attempt = 0
        connectedAt = nil
        phase = .connecting
        return [.cancelSchedule, .connect(.user)]
    }

    /// The user closed the session.
    public mutating func userClosed() -> [Effect] {
        phase = .idle
        attempt = 0
        connectedAt = nil
        return [.cancelSchedule, .closeTransport]
    }

    /// The chip showed the notice.
    public mutating func clearNotice() {
        notice = nil
    }

    // MARK: Transport

    /// A state of the session's *current* transport (states of replaced ones must not be
    /// passed in).
    ///
    /// - Parameter resumedRemoteSession: with `.connected`: the transport continued the
    ///   remote session that was there before (a Mosh resume), so nothing was lost and
    ///   there is no "new shell" to announce.
    public mutating func transportChanged(
        _ state: ConnectionState, resumedRemoteSession: Bool = false, now: ContinuousClock.Instant
    ) -> [Effect] {
        switch state {
        case .idle, .connecting, .authenticating:
            return []
        case .connected:
            guard phase == .connecting || isReconnecting else { return [] }
            if everConnected, !resumesRemoteSession, !resumedRemoteSession, !newShellNoticeGiven {
                newShellNoticeGiven = true
                notice = .newShell
            }
            everConnected = true
            isRestored = false
            connectedAt = now
            phase = .connected
            return [.cancelSchedule]
        case .disconnected(.closedByUser):
            return []
        case .disconnected(.remoteClosed(let status?)):
            guard phase == .connected else { return [] }
            phase = .ended(exitStatus: status)
            connectedAt = nil
            return [.cancelSchedule]
        case .disconnected(let reason):
            guard phase == .connected else { return [] }
            return lost(message: reason.userMessage, now: now)
        case .failed(let error):
            guard phase == .connecting || isReconnecting else { return [] }
            return failed(error, now: now)
        }
    }

    /// The transport of a session that survives without us (`ResumableTransport`) ended
    /// because the *remote session* is over, which is not a lost connection:
    /// - its program ended: the session is over, like an exit status over SSH;
    /// - its server is gone (killed, host restarted, the stored session did not answer): a
    ///   session with a startup command starts a new one, with the usual backoff (Zellij
    ///   re-attaches); a plain shell cannot be brought back and ends.
    public mutating func remoteSessionEnded(_ end: RemoteSessionEnd, now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .connected || phase == .connecting || isReconnecting else { return [] }
        if end == .serverGone, resumesRemoteSession {
            everConnected = true
            return lost(message: "The Mosh session ended on the server.", now: now)
        }
        phase = .remoteEnded(end)
        connectedAt = nil
        return [.cancelSchedule]
    }

    /// The answer to `Effect.probe`.
    public mutating func probeFinished(alive: Bool, now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .connected, !alive else { return [] }
        return [.closeTransport] + lost(message: DisconnectReason.keepaliveTimeout.userMessage, now: now)
    }

    private var isReconnecting: Bool {
        if case .reconnecting = phase { return true }
        return false
    }

    private mutating func failed(_ error: TransportError, now: ContinuousClock.Instant) -> [Effect] {
        switch error {
        case .cancelled, .alreadyStarted:
            return []
        case .authenticationFailed:
            return stop(.authentication)
        case .hostKeyMismatch:
            return stop(.hostKeyMismatch)
        case .hostKeyUnknown, .hostKeyRejected:
            return stop(.hostKeyUnconfirmed)
        case .signingFailed, .invalidConfiguration, .knownHostsUnavailable, .protocolError, .channelRequestRefused:
            return stop(.failed(message: error.userMessage))
        case .dnsFailure, .hostUnreachable, .connectionRefused, .timeout, .channelOpenFailed, .channelClosed,
            .connectionLost, .notConnected:
            // The first connection of a session is not retried.
            guard everConnected else { return stop(.failed(message: error.userMessage)) }
            return lost(message: error.userMessage, now: now)
        }
    }

    private mutating func stop(_ attention: SessionAttention) -> [Effect] {
        phase = .needsUser(attention)
        connectedAt = nil
        return [.cancelSchedule]
    }

    /// The connection is gone (or an attempt failed): decide when to try next.
    private mutating func lost(message: String, now: ContinuousClock.Instant) -> [Effect] {
        if let connectedAt, now - connectedAt >= policy.stableAfter { attempt = 0 }
        connectedAt = nil
        let next = attempt + 1
        guard next <= policy.maxAttempts else {
            attempt = 0
            return stop(.gaveUp(message: message))
        }
        if suspended {
            // Remembered; `foregrounded` starts the attempt.
            phase = .waiting(nextAttempt: next, until: now)
            return [.cancelSchedule]
        }
        guard networkSatisfied else {
            phase = .offline
            return [.cancelSchedule]
        }
        let delay = policy.delay(beforeAttempt: next)
        if delay <= .zero { return beginAttempt(next, now: now) }
        phase = .waiting(nextAttempt: next, until: now + delay)
        return [.schedule(delay)]
    }

    private mutating func beginAttempt(_ number: Int, now: ContinuousClock.Instant) -> [Effect] {
        if suspended {
            phase = .waiting(nextAttempt: number, until: now)
            return [.cancelSchedule]
        }
        guard networkSatisfied else {
            phase = .offline
            return [.cancelSchedule]
        }
        attempt = number
        phase = .reconnecting(attempt: number)
        return [.cancelSchedule, .connect(.automatic)]
    }

    // MARK: Timer, network, lifecycle

    /// The time asked for with `Effect.schedule` has passed.
    public mutating func timerFired(now: ContinuousClock.Instant) -> [Effect] {
        guard case .waiting(let next, let until) = phase, !suspended, now >= until else { return [] }
        return beginAttempt(next, now: now)
    }

    /// The network path changed (after debouncing, see `NetworkPathTracker`).
    /// `satisfied: true` means "usable, and possibly a different network than before":
    /// waiting sessions try now, connected ones are probed, with a new connection racing
    /// the probe at once (after a change of network the old one is usually gone).
    public mutating func networkChanged(satisfied: Bool, now: ContinuousClock.Instant) -> [Effect] {
        networkSatisfied = satisfied
        guard satisfied else {
            // A running attempt fails by itself and then lands in `offline`.
            if case .waiting = phase, !suspended {
                phase = .offline
                return [.cancelSchedule]
            }
            return []
        }
        return resume(now: now)
    }

    /// The app is in the background: iOS is about to suspend it. Nothing is attempted until
    /// `foregrounded`.
    public mutating func backgrounded() -> [Effect] {
        suspended = true
        if case .waiting = phase { return [.cancelSchedule] }
        return []
    }

    /// The app is back. Sessions that look connected are probed; lost ones are retried now.
    ///
    /// - Parameter pausedFor: how long the process did not run (suspended). After a pause
    ///   of at least `policy.raceAfterPause`, a connected session races a new connection
    ///   against the probe of the old one at once; after a shorter one the new connection
    ///   only starts if the probe has not answered within `policy.preconnectDelay`. Time
    ///   suspended does not count as time connected (`stableAfter`).
    public mutating func foregrounded(now: ContinuousClock.Instant, pausedFor: Duration = .zero) -> [Effect] {
        suspended = false
        if let connectedAt, pausedFor > .zero {
            self.connectedAt = min(now, connectedAt + pausedFor)
        }
        return resume(now: now, preconnectAfter: racesAfter(pause: pausedFor) ? .zero : policy.preconnectDelay)
    }

    /// A pause this long makes a dead connection likely (`ReconnectPolicy.raceAfterPause`).
    public func racesAfter(pause: Duration) -> Bool {
        policy.raceAfterPause.map { pause >= $0 } ?? false
    }

    /// The app is back after a long pause while an automatic attempt was under way: that
    /// attempt is most likely stuck in a handshake that died with the suspension, so it is
    /// started over (same attempt number). For transports that reconnect (SSH) only; a
    /// transport that resumes (Mosh) gives its own handshake its time again.
    public mutating func restartStuckAttempt(now: ContinuousClock.Instant) -> [Effect] {
        guard case .reconnecting = phase, !suspended, networkSatisfied else { return [] }
        return [.cancelSchedule, .connect(.automatic)]
    }

    private mutating func resume(now: ContinuousClock.Instant, preconnectAfter: Duration = .zero) -> [Effect] {
        guard !suspended else { return [] }
        switch phase {
        case .connected:
            guard policy.raceAfterPause != nil else { return [.probe(timeout: policy.probeTimeout)] }
            return [.probe(timeout: policy.probeTimeout), .preconnect(after: preconnectAfter)]
        case .waiting(let next, _):
            return beginAttempt(next, now: now)
        case .offline:
            // A new network: the backoff starts over.
            return beginAttempt(1, now: now)
        case .needsUser(.gaveUp):
            return beginAttempt(1, now: now)
        case .idle, .connecting, .reconnecting, .needsUser, .ended, .remoteEnded:
            return []
        }
    }
}

// MARK: - Texts

/// The state chip over the terminal.
public struct SessionChip: Equatable, Sendable {
    public var text: String
    public var indicator: SessionIndicator
    /// A tap on the chip retries (`ReconnectMachine.userRetry`).
    public var tapRetries: Bool
    /// An attempt is running: show a spinner.
    public var isBusy: Bool
    /// A tap on the chip tries Mosh again (the session runs over the SSH fallback).
    public var tapRetriesMosh = false
}

/// A connection that may or may not have survived (the app came back from suspension, or
/// the network changed) is being checked, and replaced if it is dead: `SessionRuntime`
/// reports since when (`Snapshot.wakingSince`) until the old connection answered or the
/// new one shows its first screen.
public enum SessionWake {
    /// Nothing is shown for this long: no chip, no dimming. Most wake-ups are resolved
    /// within it (a live connection answers in a round trip), and a chip that flashes for a
    /// moment is worse than none. Keys typed within it may be replayed into a replacement
    /// connection (`SessionRuntime`, `heldInputMaxBytes`).
    public static let grace = Duration.milliseconds(400)

    /// Still within the grace.
    public static func isQuiet(since: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        guard let since else { return false }
        return now - since < grace
    }
}

extension SessionPhase {
    /// The screen is not live and should be dimmed (not counting a roaming session's
    /// silence, see `SessionLinkState.isStale`). During a wake-up: not within the grace;
    /// after it, also while the old connection still looks connected but is being checked.
    public func looksDisconnected(wakingSince: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        if SessionWake.isQuiet(since: wakingSince, now: now) {
            switch self {
            case .connected, .reconnecting: return false
            default: return true
            }
        }
        if wakingSince != nil, self == .connected { return true }
        return !isConnected
    }

    /// The dot in the switcher.
    public var indicator: SessionIndicator {
        switch self {
        case .idle, .ended, .remoteEnded, .offline, .waiting: .disconnected
        case .connecting: .connecting
        case .connected: .connected
        case .reconnecting: .reconnecting
        case .needsUser: .failed
        }
    }

    /// The word next to the dot.
    public var label: String {
        switch self {
        case .idle: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting"
        case .waiting, .offline: "Offline"
        case .ended, .remoteEnded: "Ended"
        case .needsUser(.authentication): "Authentication needed"
        case .needsUser(.hostKeyMismatch): "Host key mismatch"
        case .needsUser(.hostKeyUnconfirmed): "Host key not confirmed"
        case .needsUser(.gaveUp), .needsUser(.failed): "Failed"
        }
    }

    /// The live screen is usable.
    public var isConnected: Bool { self == .connected }

    /// The session is over until the user acts: nothing is running or scheduled.
    public var isSettled: Bool {
        switch self {
        case .idle, .needsUser, .ended, .remoteEnded: true
        case .connecting, .connected, .reconnecting, .waiting, .offline: false
        }
    }

    /// A longer explanation for the card shown in states that need the user; `nil` in the
    /// states the chip alone covers.
    public var cardMessage: String? {
        switch self {
        case .needsUser(.authentication):
            "The server asks for a password. Tap Sign in to enter it."
        case .needsUser(.hostKeyMismatch):
            nil  // The mismatch has its own blocking screen.
        case .needsUser(.hostKeyUnconfirmed):
            "The host key is not in the known hosts. Tap Retry to review it."
        case .needsUser(.gaveUp(let message)):
            "Reconnecting did not work. \(message)"
        case .needsUser(.failed(let message)):
            message
        case .ended(let status):
            switch status {
            case 0:
                "The remote program ended."
            // What a shell answers for a command it cannot find or run. On a host without
            // Zellij that is the startup command a new host is given.
            case 127:
                "The startup command was not found on the host (exit status 127). Install it there, or clear the startup command in the host's settings to get a plain shell."
            case 126:
                "The startup command could not be run on the host (exit status 126). Check it in the host's settings, or clear it to get a plain shell."
            default:
                "The remote program ended with exit status \(status)."
            }
        case .remoteEnded(.programEnded):
            "The remote program ended."
        case .remoteEnded(.serverGone):
            "The Mosh session ended on the server (its server process is gone), and the shell with it. Reopen starts a new one."
        case .idle, .connecting, .connected, .reconnecting, .waiting, .offline:
            nil
        }
    }

    /// The label of the card's main button.
    public var retryLabel: String {
        switch self {
        case .ended, .remoteEnded: "Reopen"
        case .needsUser(.authentication): "Sign in"
        default: "Retry"
        }
    }

    /// The chip for this phase; `nil` while connected with nothing to say, and before the
    /// start.
    ///
    /// - Parameters:
    ///   - link: the link of a roaming session (Mosh). Silence is not a lost connection:
    ///     the phase stays `connected` and the chip says for how long nothing was heard.
    ///   - fallbackNotice: why the session runs over the SSH fallback, while that is news.
    ///   - resumingSince: the session is being brought back from a stored remote session
    ///     after the app was ended (Mosh), since then. Its first attempt is not a
    ///     reconnect: nothing was lost, the screen only has to be fetched again. It says
    ///     "Resuming…" for `SessionLinkState.resumeGrace`, then what the phase says.
    ///   - wakingSince: the connection is being checked (and replaced if dead) since then
    ///     (`SessionRuntime.Snapshot.wakingSince`). Nothing is said within
    ///     `SessionWake.grace`; after it, "Reconnecting…" also while the old connection still
    ///     counts as connected.
    public func chip(
        notice: ReconnectMachine.Notice? = nil, link: SessionLinkState? = nil, fallbackNotice: String? = nil,
        resumingSince: ContinuousClock.Instant? = nil, wakingSince: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant
    ) -> SessionChip? {
        if let wakingSince {
            switch self {
            case .connected, .reconnecting(attempt: 1):
                if SessionWake.isQuiet(since: wakingSince, now: now) { return nil }
                if self == .connected {
                    return SessionChip(text: "Reconnecting…", indicator: .reconnecting, tapRetries: false, isBusy: true)
                }
            default:
                break
            }
        }
        switch self {
        case .idle:
            return nil
        case .connecting:
            return SessionChip(text: "Connecting…", indicator: .connecting, tapRetries: false, isBusy: true)
        case .connected:
            if let text = link?.chipText(now: now) {
                return SessionChip(text: text, indicator: .reconnecting, tapRetries: false, isBusy: false)
            }
            if let fallbackNotice {
                return SessionChip(
                    text: fallbackNotice, indicator: .reconnecting, tapRetries: false, isBusy: false,
                    tapRetriesMosh: true)
            }
            guard notice == .newShell else { return nil }
            return SessionChip(
                text: "New shell — the previous one ended", indicator: .connected, tapRetries: false, isBusy: false)
        case .reconnecting(let attempt):
            if attempt == 1, let resumingSince, now - resumingSince < SessionLinkState.resumeGrace {
                return SessionChip(text: "Resuming…", indicator: .connecting, tapRetries: false, isBusy: true)
            }
            let text = attempt > 1 ? "Reconnecting… (attempt \(attempt))" : "Reconnecting…"
            return SessionChip(text: text, indicator: .reconnecting, tapRetries: false, isBusy: true)
        case .waiting(_, let until):
            let seconds = max(1, Int(((until - now) + .milliseconds(999)).components.seconds))
            return SessionChip(
                text: "Offline — retry in \(seconds) s", indicator: .disconnected, tapRetries: true, isBusy: false)
        case .offline:
            return SessionChip(
                text: "Offline — waiting for network", indicator: .disconnected, tapRetries: true, isBusy: false)
        case .needsUser(.authentication):
            return SessionChip(text: "Authentication needed", indicator: .failed, tapRetries: true, isBusy: false)
        case .needsUser(.hostKeyMismatch):
            return SessionChip(text: "Host key mismatch", indicator: .failed, tapRetries: false, isBusy: false)
        case .needsUser(.hostKeyUnconfirmed):
            return SessionChip(text: "Host key not confirmed", indicator: .failed, tapRetries: true, isBusy: false)
        case .needsUser(.gaveUp):
            return SessionChip(text: "Offline — tap to retry", indicator: .failed, tapRetries: true, isBusy: false)
        case .needsUser(.failed):
            return SessionChip(text: "Connection failed", indicator: .failed, tapRetries: true, isBusy: false)
        case .ended, .remoteEnded(.programEnded):
            return SessionChip(text: "Session ended", indicator: .disconnected, tapRetries: false, isBusy: false)
        case .remoteEnded(.serverGone):
            return SessionChip(
                text: "Session ended on the server", indicator: .disconnected, tapRetries: false, isBusy: false)
        }
    }
}
