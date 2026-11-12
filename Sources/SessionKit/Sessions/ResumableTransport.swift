import Transport

/// How a remote session that survives without its client (Mosh) came to an end.
public enum RemoteSessionEnd: Equatable, Sendable {
    /// The remote program ended (shell `exit`, Zellij detach or quit). No exit status is
    /// known: Mosh does not carry one.
    case programEnded
    /// The server side of the session is gone (the server process was killed, the host
    /// restarted) or the session can no longer be continued.
    case serverGone
}

/// Whether the server of a roaming session is heard.
public enum SessionLinkEvent: Equatable, Sendable {
    case inContact
    /// Nothing was heard for `silence` (at the time of the event).
    case noContact(silence: Duration)
}

/// Why a session runs over a plain connection (SSH) although its profile asks for a
/// roaming one (Mosh).
public struct TransportFallback: Equatable, Sendable {
    /// For the state chip, once: "Mosh unreachable (UDP blocked?) — using SSH".
    public var notice: String
    /// One sentence for lists and cards.
    public var detail: String

    public init(notice: String, detail: String) {
        self.notice = notice
        self.detail = detail
    }
}

/// A transport whose remote session survives without the client and can be picked up
/// again (`ResumeStrategy.resumeInPlace`): `MoshSessionTransport`, or a scripted one in
/// tests. `SessionRuntime` uses it to roam instead of reconnecting.
public protocol ResumableTransport: TerminalTransport {
    /// Connected in the roaming way right now. `false` while connecting, after the end, and
    /// when the transport fell back to a plain connection (then it is probed and
    /// reconnected like any SSH connection).
    var isRoaming: Bool { get }
    /// This connection continued a remote session that existed before (resume from a
    /// stored snapshot), rather than starting a new one.
    var continuedRemoteSession: Bool { get }
    /// Contact changes while roaming. Single consumer. Finishes with the transport.
    var linkEvents: AsyncStream<SessionLinkEvent> { get }
    /// The network path changed, or the app is back from suspension: send from the
    /// current address with a fresh socket. Never ends the session.
    func rebind() async
    /// The app is about to be suspended: store what a later process needs to resume.
    func prepareForSuspension() async
    /// Set before a terminal state is published, when that end is the remote session's.
    var remoteEnd: RemoteSessionEnd? { get }
    /// Set before `.connected` is published, when the connection is the plain fallback.
    var fallback: TransportFallback? { get }
}

/// What the UI needs to know about the link of a roaming session that is connected.
public struct SessionLinkState: Equatable, Sendable {
    /// Since when the server is not heard (never earlier than the app's last return to
    /// the foreground); `nil` while it is.
    public var silentSince: ContinuousClock.Instant?
    /// The system has a usable network path.
    public var networkAvailable: Bool
    /// Since when the system has no usable network path (never earlier than the app's last
    /// return to the foreground); `nil` while it has one.
    public var offlineSince: ContinuousClock.Instant?

    /// Silence, or being without a network, shorter than this is not shown.
    ///
    /// The transport reports silence by itself: after about 5 s while the app runs, and
    /// 3 s after the app woke up from suspension if the server did not answer by then
    /// (time spent suspended is never silence; `docs/mosh.md`, "Waking up"). The answer
    /// to the wake probe normally takes one round trip, so on return to the foreground
    /// nothing is shown at all. This constant is what "no network" waits before it says
    /// so, and the lower bound for a silence that the runtime clamped to the return.
    public static let chipAfter = Duration.seconds(2)
    /// A session that is being brought back after the app was ended says "Resuming…" for
    /// at most this long; then the ordinary chip of the phase takes over.
    public static let resumeGrace = Duration.seconds(3)
    /// After this much silence the screen is dimmed: it may be stale.
    public static let dimAfter = Duration.seconds(15)
    /// After this much silence, with a network, the UI offers to start a new session.
    public static let restartOfferAfter = Duration.seconds(30)

    public init(
        silentSince: ContinuousClock.Instant? = nil, networkAvailable: Bool = true,
        offlineSince: ContinuousClock.Instant? = nil
    ) {
        self.silentSince = silentSince
        self.networkAvailable = networkAvailable
        self.offlineSince = networkAvailable ? nil : offlineSince
    }

    public func silence(now: ContinuousClock.Instant) -> Duration? {
        silentSince.map { max(.zero, now - $0) }
    }

    /// The chip says "No contact…", or that there is no network.
    public func showsChip(now: ContinuousClock.Instant) -> Bool {
        if let silence = silence(now: now), silence >= Self.chipAfter { return true }
        // "Offline" is the path monitor's word, and it needs no silence to be true.
        if let offlineSince, now - offlineSince >= Self.chipAfter { return true }
        return false
    }

    /// The screen may be out of date: dim it.
    public func isStale(now: ContinuousClock.Instant) -> Bool {
        silence(now: now).map { $0 >= Self.dimAfter } ?? false
    }

    /// Silence for so long, although there is a network, that the server may be gone
    /// without anybody telling us (behind NAT there is no ICMP).
    public func offersRestart(now: ContinuousClock.Instant) -> Bool {
        networkAvailable && (silence(now: now).map { $0 >= Self.restartOfferAfter } ?? false)
    }

    /// When the answer of `showsChip`, `isStale` or `offersRestart` changes next; `nil`
    /// when it will not by itself.
    public func nextChange(after now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        var times: [ContinuousClock.Instant] = []
        if let silentSince {
            times += [Self.chipAfter, Self.dimAfter, Self.restartOfferAfter].map { silentSince + $0 }
        }
        if let offlineSince { times.append(offlineSince + Self.chipAfter) }
        return times.filter { $0 > now }.min()
    }

    /// "No contact for 12 s…", or what to say without a network.
    public func chipText(now: ContinuousClock.Instant) -> String? {
        guard showsChip(now: now) else { return nil }
        guard networkAvailable else { return "No network — the session waits" }
        guard let silence = silence(now: now) else { return nil }
        return "No contact for \(Self.format(silence))…"
    }

    /// 12 s, 3 min, 2 h.
    static func format(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        if seconds < 100 { return "\(max(seconds, 1)) s" }
        if seconds < 100 * 60 { return "\(seconds / 60) min" }
        return "\(seconds / 3600) h"
    }
}
