/// The kind of interface the system's default route uses.
public enum NetworkInterfaceKind: String, Equatable, Sendable {
    case wifi
    case cellular
    case wired
    case other
    case none
}

/// What the app's path monitor (`NWPathMonitor`) reports, reduced to what matters here.
public struct NetworkPathSnapshot: Equatable, Sendable {
    /// There is a usable route.
    public var isSatisfied: Bool
    public var interface: NetworkInterfaceKind
    /// Anything else that tells two usable paths apart (interface names, "expensive").
    /// With a VPN the interface kind can stay the same across a Wi-Fi → cellular switch;
    /// the signature then still differs.
    public var signature: String

    public init(isSatisfied: Bool, interface: NetworkInterfaceKind, signature: String = "") {
        self.isSatisfied = isSatisfied
        self.interface = isSatisfied ? interface : .none
        self.signature = isSatisfied ? signature : ""
    }

    public static let offline = NetworkPathSnapshot(isSatisfied: false, interface: .none)
}

/// The app's source of path changes: `NWPathMonitor` on iOS, a fake in tests. The handler
/// may be called on any thread and repeatedly with the same snapshot.
public protocol NetworkPathMonitoring: AnyObject, Sendable {
    func start(onChange: @escaping @Sendable (NetworkPathSnapshot) -> Void)
    func stop()
}

/// Turns raw path updates into the two things sessions care about, without flapping.
///
/// A network switch arrives as a burst of updates (Wi-Fi gone, nothing, cellular up, …).
/// Each change (re)starts a short settle time; only the path that holds for that long is
/// acted on:
/// - `offline`: there is no network now and there was one before. Sessions show "Offline"
///   and stop retrying.
/// - `online`: there is a network after some change: it came back, the interface is another
///   one, or it flapped and returned. TCP connections may have died silently, so sessions
///   are probed and the dead ones reconnected now rather than after a TCP timeout.
///
/// The first report is taken at once and only matters when it says "no network". Sessions
/// do not wait for it: until the monitor says otherwise there is a network.
///
/// A usable path after a settled "offline" is taken at once too: coming back is good news,
/// and sessions that wait for a network should not wait another settle time for it (a
/// further change only probes again). Going offline and switching between usable paths
/// keep the settle time.
///
/// Time suspended does not count as settle time: a path that was pending when the app was
/// suspended has not "held" for the whole pause, so `wake` starts its settle time again.
public struct NetworkPathTracker: Sendable {
    public enum Decision: Equatable, Sendable {
        case offline
        case online
    }

    public let settleTime: Duration
    /// The path that sessions were last told about.
    public private(set) var settled: NetworkPathSnapshot?
    private var pending: NetworkPathSnapshot?
    private var deadline: ContinuousClock.Instant?

    public init(settleTime: Duration = .milliseconds(700)) {
        self.settleTime = settleTime
    }

    /// No usable network, as far as sessions were told.
    public var isOffline: Bool { settled?.isSatisfied == false }

    /// A raw update from the monitor. Returns how long to wait before calling `settle`
    /// (replacing an earlier wait), or `nil` when nothing changed.
    public mutating func update(_ path: NetworkPathSnapshot, now: ContinuousClock.Instant) -> Duration? {
        guard path != (pending ?? settled) else { return nil }
        pending = path
        let backOnline = settled?.isSatisfied == false && path.isSatisfied
        let wait: Duration = settled == nil || backOnline ? .zero : settleTime
        deadline = now + wait
        return wait
    }

    /// The app runs again after a suspension. Returns the wait before `settle` when a path
    /// is pending (its settle time starts again now), `nil` otherwise.
    public mutating func wake(now: ContinuousClock.Instant) -> Duration? {
        guard let pending, deadline != nil else { return nil }
        let backOnline = settled?.isSatisfied == false && pending.isSatisfied
        let wait: Duration = settled == nil || backOnline ? .zero : settleTime
        deadline = now + wait
        return wait
    }

    /// Call when the wait returned by the latest `update` is over.
    public mutating func settle(now: ContinuousClock.Instant) -> Decision? {
        guard let path = pending, let deadline, now >= deadline else { return nil }
        let previous = settled
        settled = path
        pending = nil
        self.deadline = nil
        guard let previous else { return path.isSatisfied ? nil : .offline }
        if !path.isSatisfied { return previous.isSatisfied ? .offline : nil }
        // Usable after a change of any kind, including "went away and came back".
        return .online
    }
}
