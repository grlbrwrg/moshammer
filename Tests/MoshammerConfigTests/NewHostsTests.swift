import Foundation
import Testing
@testable import MoshammerConfig

/// `[new_hosts]` and the setups of the first launch (ADR 0029).
@Suite struct NewHostsTests {
    // MARK: The table

    @Test func absentTableGivesTodaysDefaultsAndIsNotWritten() throws {
        let c = try load(defaultTOML()).configuration
        #expect(c.newHosts == NewHostDefaults())
        #expect(c.newHosts.isEmpty)
        #expect(!ConfigCodec.encode(c).contains("new_hosts"))

        let p = c.newProfile(id: "box", sshKey: "k1")
        #expect(p == Profile(id: "box", name: "", host: "", user: "", sshKey: "k1"))
        #expect(p.startupCommand == "zellij attach -c box")
    }

    @Test func readsEveryKeyAndWritesItBack() throws {
        let loaded = try load(freshTOML(appending: """
            [new_hosts]
            startup_command = ""
            keybar = "plain-shell"
            gestures = "sessions-only"
            theme = "solarized-dark"
            menu = "default"

            [new_hosts.scroll]
            mode = "scrollback"

            """))
        #expect(loaded.warnings.isEmpty, "\(loaded.warnings)")
        let n = loaded.configuration.newHosts
        #expect(n.startupCommand == "")
        #expect(n.keyBar == "plain-shell")
        #expect(n.gestures == "sessions-only")
        #expect(n.theme == "solarized-dark")
        #expect(n.menu == "default")
        #expect(n.scroll == ScrollSettings(mode: .scrollback))

        let again = try load(ConfigCodec.encode(loaded.configuration)).configuration
        #expect(again == loaded.configuration)
    }

    @Test func unknownKeysAreKeptWithAWarning() throws {
        let loaded = try load(defaultTOML(appending: "[new_hosts]\nfuture = 1\n"))
        #expect(loaded.warnings.map(\.path) == ["new_hosts.future"])
        #expect(ConfigCodec.encode(loaded.configuration).contains("future = 1"))
    }

    @Test func aNewProfileTakesTheDefaults() throws {
        var c = Presets.defaultConfiguration
        c.themes.append(Presets.nord)
        c.menus.append(Presets.compactMenu)
        c.newHosts = NewHostDefaults(startupCommand: "tmux new -A -s main", keyBar: "plain-shell",
                                     gestures: "sessions-only", theme: "nord", menu: "compact",
                                     scroll: Presets.scrollPresets.first { $0.id == "pages" }!.settings)
        let p = c.newProfile(id: "box", sshKey: nil)
        #expect(p.startupCommand == "tmux new -A -s main")
        #expect(p.keyBar == "plain-shell")
        #expect(p.gestures == "sessions-only")
        #expect(p.theme == "nord")
        #expect(p.menu == "compact")
        #expect(p.scroll.mode == .keys)
        #expect(p.scroll.up == .key("page_up"))
        #expect(c.validate().isEmpty)
    }

    @Test func aMissingReferenceFallsBackWithAWarning() throws {
        let loaded = try load(defaultTOML(appending: """
            [new_hosts]
            keybar = "gone"
            gestures = "gone"
            theme = "gone"
            menu = "gone"

            """))
        let warnings = loaded.warnings.filter { $0.severity == .warning }.map(\.path)
        #expect(warnings == ["new_hosts.keybar", "new_hosts.gestures", "new_hosts.theme", "new_hosts.menu"])
        #expect(loaded.warnings.allSatisfy { $0.severity == .warning })
        let p = loaded.configuration.newProfile(id: "box", sshKey: nil)
        #expect(p.keyBar == Presets.claudeZellijKeyBarID)
        #expect(p.gestures == Presets.defaultGestureMapID)
        #expect(p.theme == Presets.defaultThemeID)
        #expect(p.menu == nil)
    }

    @Test func scrollIsCheckedAsForAHost() {
        let found = issues(defaultTOML(appending: """
            [new_hosts.scroll]
            mode = "keys"
            pixels_per_step = 0

            """))
        #expect(errorPaths(found).sorted() == [
            "new_hosts.scroll.down", "new_hosts.scroll.pixels_per_step", "new_hosts.scroll.up",
        ])
    }

    @Test func changesAreSummarisedAndTheStartupCommandIsSensitive() {
        let old = Presets.defaultConfiguration
        var new = old
        new.newHosts.startupCommand = ""
        new.newHosts.keyBar = "plain-shell"
        let summary = old.changes(to: new)
        let group = summary.groups.first { $0.title == "New hosts" }
        #expect(group?.lines.map(\.text) == ["startup_command the default → \"\"", "keybar the default → \"plain-shell\""])
        #expect(group?.lines.first?.sensitive == true)
        #expect(summary.sensitiveCount == 1)
    }

    // MARK: A fresh install

    @Test func aFreshInstallHasBothKeyBarsAndGestureMaps() {
        let c = Presets.defaultConfiguration
        #expect(c.keyBars.map(\.id) == [Presets.claudeZellijKeyBarID, "plain-shell"])
        #expect(c.gestureMaps.map(\.id) == [Presets.defaultGestureMapID, "sessions-only"])
        #expect(c.newHosts.isEmpty)
    }

    // MARK: Setups

    @Test func plainShellSetup() {
        let c = HostSetup.plainShell.applied(to: Presets.defaultConfiguration)
        #expect(c.validate().isEmpty)
        let p = c.newProfile(id: "box", sshKey: nil)
        #expect(p.startupCommand == "")
        #expect(p.keyBar == "plain-shell")
        #expect(p.gestures == "sessions-only")
        #expect(p.scroll.mode == .scrollback)
        #expect(p.theme == Presets.defaultThemeID)
        #expect(p.menu == nil)
    }

    @Test func codingAgentsSetupGivesTodaysHosts() {
        let c = HostSetup.codingAgentsInZellij.applied(to: Presets.defaultConfiguration)
        #expect(c.validate().isEmpty)
        #expect(c.newHosts.startupCommand == nil)
        #expect(c.newProfile(id: "box", sshKey: "k") == Profile(id: "box", name: "", host: "", user: "", sshKey: "k"))
    }

    @Test func applyingAddsThePresetsItNamesOnce() {
        var setup = HostSetup.plainShell
        setup.theme = "nord"
        setup.menu = "compact"
        var start = Presets.defaultConfiguration
        start.keyBars = [Presets.claudeZellijKeyBar]
        start.gestureMaps = [Presets.defaultGestureMap]
        let c = setup.applied(to: start)
        #expect(c.keyBars.map(\.id) == [Presets.claudeZellijKeyBarID, "plain-shell"])
        #expect(c.gestureMaps.map(\.id) == [Presets.defaultGestureMapID, "sessions-only"])
        #expect(c.themes.map(\.id).filter { $0 == "nord" }.count == 1)
        #expect(c.menus.map(\.id) == [Presets.defaultMenuID, "compact"])
        #expect(setup.applied(to: c) == c)
        #expect(c.validate().isEmpty)
    }

    @Test func applyingKeepsAnEditedPresetAndUnknownKeys() {
        var start = Presets.defaultConfiguration
        start.keyBars[1].name = "Mine"
        start.newHosts.extra = ["future": .integer(1)]
        let c = HostSetup.plainShell.applied(to: start)
        #expect(c.keyBars[1].name == "Mine")
        #expect(c.newHosts.extra == ["future": .integer(1)])
    }

    @Test func aCommandIsTrimmedAndABlankOneIsAPlainShell() {
        var setup = HostSetup.plainShell
        setup.startup = .command("  tmux new -A -s main \n")
        #expect(setup.newHostDefaults.startupCommand == "tmux new -A -s main")
        setup.startup = .command("   ")
        #expect(setup.newHostDefaults.startupCommand == "")
    }

    @Test func choosingWhatRunsSuggestsTheRest() {
        var setup = HostSetup.plainShell
        setup.theme = "nord"
        setup.chooseStartup(.zellij)
        #expect(setup.keyBar == Presets.claudeZellijKeyBarID)
        #expect(setup.gestures == Presets.defaultGestureMapID)
        #expect(setup.scroll.mode == .wheel)
        #expect(setup.theme == "nord")

        setup.chooseStartup(.command("tmux new -A -s main"))
        #expect(setup.keyBar == "plain-shell")
        #expect(setup.gestures == "sessions-only")
        // A multiplexer of its own draws its screen: wheel events, not the local scrollback.
        #expect(setup.scroll.mode == .wheel)

        setup.chooseStartup(.plainShell)
        #expect(setup.scroll.mode == .scrollback)
    }

    @Test func readsBackWhatWasApplied() {
        var setup = HostSetup.plainShell
        setup.startup = .command("tmux")
        setup.theme = "solarized-light"
        let c = setup.applied(to: Presets.defaultConfiguration)
        #expect(HostSetup(c) == setup)
        #expect(HostSetup(Presets.defaultConfiguration) == .codingAgentsInZellij)
    }
}
