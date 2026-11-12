import Foundation

/// What is needed to bring one session back: which profile, and the startup command when
/// the session was opened for a particular Zellij session. No secrets: a password that was
/// typed but not saved lives in memory only and is asked for again.
public struct SessionRestoreRecord: Codable, Equatable, Sendable {
    public var profileID: String
    /// Replaces the profile's `startup_command` for this session; `nil` = the profile's own.
    public var startupCommand: String?
    /// What the switcher shows next to the profile name (the Zellij session name).
    public var detail: String?
    /// For a Mosh session: the key under which its `MoshSessionSnapshot` is kept in secret
    /// storage (`MoshSnapshotStore`), so the next process can resume the very session. A
    /// random id, not a secret: the snapshot itself (with the session key) never comes
    /// near this file. Absent in files written before M6 and for SSH sessions.
    public var moshSnapshot: String?

    public init(
        profileID: String, startupCommand: String? = nil, detail: String? = nil, moshSnapshot: String? = nil
    ) {
        self.profileID = profileID
        self.startupCommand = startupCommand
        self.detail = detail
        self.moshSnapshot = moshSnapshot
    }
}

/// The live sessions at the moment the app went to the background.
public struct SessionRestoreState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var sessions: [SessionRestoreRecord]
    /// Index into `sessions` of the active one.
    public var activeIndex: Int?
    /// The terminal was on screen (not the home screen).
    public var terminalShown: Bool
    /// The terminal's last grid size, so restored sessions can start before a terminal
    /// view exists.
    public var cols: Int?
    public var rows: Int?

    public init(
        sessions: [SessionRestoreRecord], activeIndex: Int?, terminalShown: Bool, cols: Int? = nil, rows: Int? = nil
    ) {
        version = Self.currentVersion
        self.sessions = sessions
        self.activeIndex = activeIndex
        self.terminalShown = terminalShown
        self.cols = cols
        self.rows = rows
    }
}

/// Keeps `SessionRestoreState` in a small JSON file (Application Support), written when the
/// app goes to the background and whenever the set of sessions changes.
///
/// iOS may end a suspended app at any time without telling it. With this file the next
/// launch opens the same sessions again; with SSH + Zellij that puts the user back where
/// they were. An unreadable or newer file is ignored.
public struct SessionRestoreStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> SessionRestoreState? {
        guard let data = try? Data(contentsOf: fileURL),
            let state = try? JSONDecoder().decode(SessionRestoreState.self, from: data),
            state.version == SessionRestoreState.currentVersion, !state.sessions.isEmpty
        else { return nil }
        return state
    }

    /// Writes the state; with no sessions the file is removed.
    public func save(_ state: SessionRestoreState) {
        guard !state.sessions.isEmpty else {
            clear()
            return
        }
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
