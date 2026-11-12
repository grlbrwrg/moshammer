import TerminalCore

/// Identifies one live session for the life of the process. Never reused.
public struct SessionID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public var description: String { "session-\(rawValue)" }
}

/// What the switcher shows for one session, apart from its connection state (that lives in
/// the session's `ReconnectMachine`).
public struct SessionListEntry: Equatable, Sendable, Identifiable {
    public let id: SessionID
    public var profileID: String
    /// The profile's display name.
    public var name: String
    /// What distinguishes this session from others of the same profile (the Zellij session
    /// it was opened for); `nil` for the profile's own startup command.
    public var detail: String?
    /// The last output or input, on a clock that keeps running while the device sleeps.
    public var lastActivity: ContinuousClock.Instant?
    /// Output arrived while the session was not on screen.
    public var hasUnseenOutput = false
    /// The bell rang while the session was not on screen.
    public var hasUnseenBell = false

    public var hasBadge: Bool { hasUnseenOutput || hasUnseenBell }

    /// `name`, or `name · detail`.
    public var title: String { detail.map { "\(name) · \($0)" } ?? name }
}

/// The live sessions in switcher order, and which one is on screen. Pure: the app keeps the
/// UIKit objects and the connections in a parallel dictionary keyed by `SessionID`.
///
/// - New sessions are appended; the order never changes otherwise, so "session 2" stays
///   session 2 until a session before it is closed.
/// - Exactly one session is active while there are any.
/// - Badges (output, bell) are set only for sessions that are not on screen and are cleared
///   when the session is shown.
public struct SessionList: Sendable {
    public private(set) var entries: [SessionListEntry] = []
    public private(set) var activeID: SessionID?
    /// The active session is actually on screen (the terminal is shown, not the home
    /// screen, and the app is not covered). Badges collect while it is not.
    public private(set) var isActiveVisible = false
    private var nextID = 1

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public var active: SessionListEntry? { activeID.flatMap(entry) }

    public func entry(_ id: SessionID) -> SessionListEntry? {
        entries.first { $0.id == id }
    }

    /// 0-based position in the switcher.
    public func index(of id: SessionID) -> Int? {
        entries.firstIndex { $0.id == id }
    }

    /// The live sessions of a profile, in switcher order.
    public func sessions(forProfile profileID: String) -> [SessionID] {
        entries.filter { $0.profileID == profileID }.map(\.id)
    }

    /// A session other than the visible one has a badge.
    public var hasBackgroundBadge: Bool {
        entries.contains { $0.hasBadge && !isVisible($0.id) }
    }

    public func isVisible(_ id: SessionID) -> Bool {
        isActiveVisible && id == activeID
    }

    // MARK: Changes

    /// Appends a session. It becomes the active one when `activate` is set or when it is
    /// the only one.
    @discardableResult
    public mutating func add(
        profileID: String, name: String, detail: String? = nil, activate: Bool = true,
        now: ContinuousClock.Instant? = nil
    ) -> SessionID {
        let id = SessionID(rawValue: nextID)
        nextID += 1
        entries.append(SessionListEntry(id: id, profileID: profileID, name: name, detail: detail, lastActivity: now))
        if activate || activeID == nil { activeID = id }
        return id
    }

    /// The session's profile was renamed in the config.
    public mutating func rename(_ id: SessionID, to name: String) {
        guard let index = index(of: id) else { return }
        entries[index].name = name
    }

    /// Removes a session. When it was the active one, its neighbour takes over: the one
    /// before it, else the one after it. Returns the active session afterwards.
    @discardableResult
    public mutating func remove(_ id: SessionID) -> SessionID? {
        guard let index = index(of: id) else { return activeID }
        entries.remove(at: index)
        if activeID == id {
            if entries.isEmpty {
                activeID = nil
                isActiveVisible = false
            } else {
                activeID = entries[max(0, index - 1)].id
                clearBadgeIfVisible()
            }
        }
        return activeID
    }

    /// Makes `id` the active session. `false` when there is no such session.
    @discardableResult
    public mutating func activate(_ id: SessionID) -> Bool {
        guard index(of: id) != nil else { return false }
        activeID = id
        clearBadgeIfVisible()
        return true
    }

    /// The terminal screen with the active session came on screen or left it.
    public mutating func setActiveVisible(_ visible: Bool) {
        isActiveVisible = visible && activeID != nil
        clearBadgeIfVisible()
    }

    private mutating func clearBadgeIfVisible() {
        guard isActiveVisible, let activeID, let index = index(of: activeID) else { return }
        entries[index].hasUnseenOutput = false
        entries[index].hasUnseenBell = false
    }

    // MARK: Switching

    /// The session a switch action leads to: the next or previous one (wrapping around) or
    /// the one at a 1-based position. `nil` when that is the active session already, or
    /// when there is no such session.
    public func target(_ target: SessionSwitchTarget) -> SessionID? {
        guard !entries.isEmpty else { return nil }
        let current = activeID.flatMap(index(of:))
        let found: Int
        switch target {
        case .next:
            found = current.map { ($0 + 1) % entries.count } ?? 0
        case .previous:
            found = current.map { ($0 + entries.count - 1) % entries.count } ?? entries.count - 1
        case .index(let position):
            guard position >= 1, position <= entries.count else { return nil }
            found = position - 1
        }
        return found == current ? nil : entries[found].id
    }

    /// The order in which sessions are probed and reconnected after the app returns or the
    /// network changes: the active one first, then the others in switcher order.
    public var reconnectOrder: [SessionID] {
        let rest = entries.map(\.id).filter { $0 != activeID }
        return (activeID.map { [$0] } ?? []) + rest
    }

    // MARK: Activity

    /// Output arrived. Sets the badge unless the session is on screen.
    public mutating func noteOutput(_ id: SessionID, at now: ContinuousClock.Instant) {
        guard let index = index(of: id) else { return }
        entries[index].lastActivity = now
        if !isVisible(id) { entries[index].hasUnseenOutput = true }
    }

    /// The bell rang. Sets the bell badge unless the session is on screen. No sound.
    public mutating func noteBell(_ id: SessionID, at now: ContinuousClock.Instant) {
        guard let index = index(of: id) else { return }
        entries[index].lastActivity = now
        if !isVisible(id) { entries[index].hasUnseenBell = true }
    }

    /// The user typed into the session.
    public mutating func noteInput(_ id: SessionID, at now: ContinuousClock.Instant) {
        guard let index = index(of: id) else { return }
        entries[index].lastActivity = now
    }

    // MARK: Texts

    /// "now", "12 s ago", "3 min ago", "2 h ago", "4 d ago".
    public static func relativeTime(since: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> String {
        guard let since else { return "no activity" }
        let seconds = max(0, Int((now - since).components.seconds))
        switch seconds {
        case ..<5: return "now"
        case ..<60: return "\(seconds) s ago"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86400) d ago"
        }
    }

    /// The toast after a switch: "2/3 · Dev box".
    public func positionLabel(_ id: SessionID) -> String? {
        guard let index = index(of: id) else { return nil }
        return "\(index + 1)/\(entries.count) · \(entries[index].title)"
    }
}
