/// What new hosts start with, as the first launch and Settings › New hosts offer it
/// (ADR 0029). Written to the file as `[new_hosts]`; `applied(to:)` also adds the presets it
/// names, so the result always validates.
public struct HostSetup: Sendable, Equatable {
    /// What runs after login.
    public enum Startup: Sendable, Equatable {
        case plainShell
        /// `zellij attach -c <host id>`.
        case zellij
        /// Another command, for example another multiplexer.
        case command(String)
    }

    public var startup: Startup
    public var keyBar: String
    public var gestures: String
    public var scroll: ScrollSettings
    public var theme: String
    public var menu: String

    public init(startup: Startup, keyBar: String, gestures: String, scroll: ScrollSettings,
                theme: String = Presets.defaultThemeID, menu: String = Presets.defaultMenuID) {
        self.startup = startup
        self.keyBar = keyBar
        self.gestures = gestures
        self.scroll = scroll
        self.theme = theme
        self.menu = menu
    }

    /// The hosts of every build before this one: Zellij, the "Claude Code + Zellij" key bar,
    /// a swipe changes the tab, wheel scrolling.
    public static let codingAgentsInZellij = HostSetup(
        startup: .zellij, keyBar: Presets.claudeZellijKeyBarID, gestures: Presets.defaultGestureMapID,
        scroll: ScrollSettings())

    /// A login shell: arrows and Ctrl keys on the key bar, two-finger swipes switch the
    /// session, a drag scrolls the local scrollback.
    public static let plainShell = HostSetup(
        startup: .plainShell, keyBar: Presets.plainShellKeyBar.id, gestures: Presets.sessionsOnlyGestureMap.id,
        scroll: ScrollSettings(mode: .scrollback))

    /// Reads `[new_hosts]` back, with the same fallbacks as "Add host".
    public init(_ configuration: Configuration) {
        let p = configuration.newProfile(id: "new", sshKey: nil)
        switch configuration.newHosts.startupCommand {
        case nil: startup = .zellij
        case ""?: startup = .plainShell
        case let command?: startup = .command(command)
        }
        keyBar = p.keyBar
        gestures = p.gestures
        scroll = p.scroll
        theme = p.theme
        menu = p.menu ?? Presets.defaultMenuID
    }

    /// Sets what runs after login and suggests the key bar, swipes and scrolling that go
    /// with it; the theme and the menu stay.
    public mutating func chooseStartup(_ startup: Startup) {
        let base: HostSetup
        switch startup {
        case .zellij: base = .codingAgentsInZellij
        case .plainShell: base = .plainShell
        case .command:
            // A multiplexer of its own draws its screen, so the local scrollback has only
            // its redraws: wheel events instead, which tmux and screen understand.
            var other = HostSetup.plainShell
            other.scroll = ScrollSettings()
            base = other
        }
        self.startup = startup
        keyBar = base.keyBar
        gestures = base.gestures
        scroll = base.scroll
    }

    /// The `[new_hosts]` table for this setup.
    public var newHostDefaults: NewHostDefaults {
        let command: String?
        switch startup {
        case .zellij: command = nil
        case .plainShell: command = ""
        case .command(let text): command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return NewHostDefaults(
            startupCommand: command, keyBar: keyBar, gestures: gestures, theme: theme,
            menu: menu == Presets.defaultMenuID ? nil : menu, scroll: scroll)
    }

    /// `configuration` with this setup as `[new_hosts]`, and with the presets it names added
    /// where the file has no entry with that id. Existing entries, edited or not, stay as
    /// they are; so do existing hosts.
    public func applied(to configuration: Configuration) -> Configuration {
        var c = configuration
        if c.keyBar(id: keyBar) == nil, let bar = Presets.keyBarPresets.first(where: { $0.id == keyBar }) {
            c.keyBars.append(bar)
        }
        if c.gestureMap(id: gestures) == nil, let map = Presets.gestureMapPresets.first(where: { $0.id == gestures }) {
            c.gestureMaps.append(map)
        }
        if c.theme(id: theme) == nil, let t = Presets.themePresets.first(where: { $0.id == theme }) {
            c.themes.append(t)
        }
        if c.menu(id: menu) == nil, menu != Presets.defaultMenuID,
            let m = Presets.menuPresets.first(where: { $0.id == menu })
        {
            c.menus.append(m)
        }
        var defaults = newHostDefaults
        defaults.extra = c.newHosts.extra
        defaults.scroll?.extra = c.newHosts.scroll?.extra ?? [:]
        c.newHosts = defaults
        return c
    }
}
