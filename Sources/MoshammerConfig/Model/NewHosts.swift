/// `[new_hosts]` (ADR 0029): what a host added in the app starts with. Every key is optional;
/// a missing one gives the built-in default, so a file without the table makes the hosts it
/// always made (Zellij, the "Claude Code + Zellij" key bar).
///
/// Only the app's "Add host" uses it. A `[[profiles]]` entry in the file keeps its own
/// defaults (`Profile.decode`): changing `[new_hosts]` never changes an existing host.
public struct NewHostDefaults: Sendable, Equatable {
    /// `nil` = `zellij attach -c <id>`; `""` = a plain shell; anything else is run as it is.
    public var startupCommand: String?
    public var keyBar: String?
    public var gestures: String?
    public var theme: String?
    public var menu: String?
    public var scroll: ScrollSettings?
    public var extra: TOMLTable

    public init(startupCommand: String? = nil, keyBar: String? = nil, gestures: String? = nil, theme: String? = nil,
                menu: String? = nil, scroll: ScrollSettings? = nil, extra: TOMLTable = [:]) {
        self.startupCommand = startupCommand
        self.keyBar = keyBar
        self.gestures = gestures
        self.theme = theme
        self.menu = menu
        self.scroll = scroll
        self.extra = extra
    }

    public var isEmpty: Bool { self == NewHostDefaults() }
}

extension Configuration {
    /// The host "Add host" starts with: `[new_hosts]` where it names something that exists,
    /// the built-in default otherwise (`validate` warns about such a reference).
    public func newProfile(id: String, sshKey: String?) -> Profile {
        let d = newHosts
        return Profile(
            id: id, name: "", host: "", user: "", sshKey: sshKey,
            startupCommand: d.startupCommand,
            keyBar: d.keyBar.flatMap { keyBar(id: $0)?.id } ?? Presets.claudeZellijKeyBarID,
            gestures: d.gestures.flatMap { gestureMap(id: $0)?.id } ?? Presets.defaultGestureMapID,
            theme: d.theme.flatMap { theme(id: $0)?.id } ?? Presets.defaultThemeID,
            menu: d.menu.flatMap { newHostMenuExists($0) ? $0 : nil },
            scroll: d.scroll ?? ScrollSettings()
        )
    }

    /// `default` needs no entry: without one it is the built-in default menu.
    func newHostMenuExists(_ id: String) -> Bool { menu(id: id) != nil || id == Presets.defaultMenuID }
}

// MARK: - TOML

extension NewHostDefaults {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> NewHostDefaults {
        var r = TableReader(t, path: path, log: log)
        let scroll = r.table("scroll").map { ScrollSettings.decode($0, path: r.at("scroll"), log: log) }
        return NewHostDefaults(
            startupCommand: r.string("startup_command"), keyBar: r.string("keybar"), gestures: r.string("gestures"),
            theme: r.string("theme"), menu: r.string("menu"), scroll: scroll, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = [:]
        if let startupCommand { t["startup_command"] = .string(startupCommand) }
        if let keyBar { t["keybar"] = .string(keyBar) }
        if let gestures { t["gestures"] = .string(gestures) }
        if let theme { t["theme"] = .string(theme) }
        if let menu { t["menu"] = .string(menu) }
        if let scroll { t["scroll"] = scroll.toTOML() }
        return .table(extra.merging(known: t))
    }
}
