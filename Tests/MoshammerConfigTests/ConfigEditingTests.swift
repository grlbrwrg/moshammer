import Testing
@testable import MoshammerConfig

@Suite struct ConfigEditingTests {
    static func config() throws -> Configuration {
        try load(defaultTOML(appending: sampleProfileTOML)).configuration
    }

    // MARK: Used by / delete guards

    @Test func usersAndDeleteGuards() throws {
        var c = try Self.config()
        #expect(c.profiles(using: .keyBar, id: "claude-zellij").map(\.id) == ["devbox", "pi"])
        #expect(c.profiles(using: .theme, id: "solarized-light").map(\.id) == ["pi"])
        #expect(c.profiles(using: .theme, id: "solarized-dark").isEmpty)

        #expect(c.deleteBlocker(.theme, id: "dracula") == "Used by Dev box. Give that host another theme first.")
        #expect(c.deleteBlocker(.keyBar, id: "claude-zellij") == "Used by Dev box and Pi. Give those hosts another key bar first.")
        #expect(c.deleteBlocker(.theme, id: "solarized-dark") == nil)

        let before = c
        do { let r = c.delete(.gestureMap, id: "default"); #expect(!r) }
        #expect(c == before)
        do { let r = c.delete(.theme, id: "solarized-dark"); #expect(r) }
        #expect(c.themes.map(\.id) == ["dracula", "solarized-light"])
        #expect(c.validate().filter { $0.severity == .error }.isEmpty)
    }

    // MARK: A plain shell with Zellij's keys

    @Test func aHostWithoutZellijIsToldThatItsKeysAreZellijs() throws {
        var c = try Self.config()
        var host = try #require(c.profiles.first { $0.id == "devbox" })
        // The default: Zellij is started, its keys are right.
        #expect(c.plainShellHint(for: host) == nil)

        host.startupCommand = ""
        let hint = try #require(c.plainShellHint(for: host))
        #expect(hint.contains("key bar “Claude Code + Zellij”"))
        #expect(hint.contains("gestures “Default”"))
        #expect(hint.contains("Plain shell"))
        // Another multiplexer is not Zellij either.
        host.startupCommand = "tmux new -A -s main"
        #expect(c.plainShellHint(for: host) != nil)

        // With a key bar and gestures that send none of Zellij's keys there is nothing to say.
        c.keyBars.append(Presets.plainShellKeyBar)
        c.gestureMaps.append(Presets.sessionsOnlyGestureMap)
        host.keyBar = Presets.plainShellKeyBar.id
        #expect(c.plainShellHint(for: host)?.contains("key bar “Claude Code + Zellij”") == false)
        host.gestures = Presets.sessionsOnlyGestureMap.id
        #expect(c.plainShellHint(for: host) == nil)
        // Scroll keys count too.
        host.scroll = ScrollSettings(mode: .keys, up: .zellij("scroll_page_up"), down: .zellij("scroll_page_down"))
        #expect(c.plainShellHint(for: host)?.contains("scrolling") == true)
    }

    @Test func duplicateGetsFreshIDsAndStaysValid() throws {
        var c = try Self.config()
        do { let r = c.duplicate(.keyBar, id: "claude-zellij"); #expect(r == "claude-zellij-copy") }
        do { let r = c.duplicate(.keyBar, id: "claude-zellij"); #expect(r == "claude-zellij-copy-2") }
        do { let r = c.duplicate(.theme, id: "dracula"); #expect(r == "dracula-copy") }
        do { let r = c.duplicate(.gestureMap, id: "default"); #expect(r == "default-copy") }
        do { let r = c.duplicate(.theme, id: "nope"); #expect(r == nil) }
        #expect(c.keyBar(id: "claude-zellij-copy")?.name == "Claude Code + Zellij copy")
        #expect(c.keyBar(id: "claude-zellij-copy")?.pages == Presets.claudeZellijKeyBar.pages)
        #expect(c.validate().filter { $0.severity == .error }.isEmpty)
    }

    @Test func newFromPresetAddsWhatItNeeds() {
        var c = Configuration(themes: [Presets.dracula])
        do { let r = c.addKeyBar(preset: Presets.claudeZellijKeyBar); #expect(r == "claude-zellij") }
        // The Zellij actions the bar uses came along.
        #expect(Set(c.zellijActions.keys) == Set(Presets.zellijActions.keys))
        do { let r = c.addKeyBar(preset: Presets.claudeZellijKeyBar); #expect(r == "claude-zellij-2") }
        #expect(c.keyBars.map(\.name) == ["Claude Code + Zellij", "Claude Code + Zellij 2"])
        do { let r = c.addKeyBar(preset: Presets.plainShellKeyBar); #expect(r == "plain-shell") }
        do { let r = c.addTheme(preset: Presets.dracula); #expect(r == "dracula-2") }
        do { let r = c.addTheme(preset: Presets.nord); #expect(r == "nord") }
        do { let r = c.addGestureMap(preset: Presets.defaultGestureMap); #expect(r == "default") }
        #expect(c.validate().filter { $0.severity == .error }.isEmpty)

        // An existing Zellij action with the same name is the user's: it is not overwritten.
        var custom = Configuration(zellijActions: ["tab_next": .key("n", alt: true)])
        custom.addKeyBar(preset: Presets.claudeZellijKeyBar)
        #expect(custom.zellijActions["tab_next"] == .key("n", alt: true))
        #expect(custom.zellijActions["tab_prev"] == Presets.zellijActions["tab_prev"])
    }

    // MARK: Zellij references

    @Test func zellijUsersAndDeleteGuard() throws {
        var c = try Self.config()
        c.profiles[0].scroll.up = .zellij("scroll_page_up")
        #expect(c.zellijActionUsers("tab_next") == ["key bar “Claude Code + Zellij”", "gesture map “Default”"])
        #expect(c.zellijActionUsers("scroll_page_up") == ["key bar “Claude Code + Zellij”", "scrolling of “Dev box”"])
        #expect(c.zellijDeleteBlocker("tab_next") != nil)
        do { let r = c.deleteZellijAction("tab_next"); #expect(!r) }
        #expect(c.zellijActions["tab_next"] != nil)

        c.zellijActions["unused"] = .key("x")
        #expect(c.zellijActionUsers("unused").isEmpty)
        do { let r = c.deleteZellijAction("unused"); #expect(r) }
        #expect(c.zellijActions["unused"] == nil)
        do { let r = c.deleteZellijAction("unused"); #expect(!r) }
    }

    @Test func zellijReferenceInsideASequenceCounts() {
        var c = Presets.defaultConfiguration
        c.zellijActions["deep"] = .key("x")
        c.gestureMaps[0].actions[.doubleTap] = .sequence([.key("a"), .sequence([.zellij("deep")])])
        #expect(c.zellijActionUsers("deep") == ["gesture map “Default”"])
        do { let r = c.renameZellijAction("deep", to: "deeper"); #expect(r) }
        #expect(c.gestureMaps[0].actions[.doubleTap] == .sequence([.key("a"), .sequence([.zellij("deeper")])]))
    }

    @Test func renamingAZellijActionUpdatesEveryReference() throws {
        var c = try Self.config()
        c.profiles[0].scroll.down = .zellij("tab_next")
        do { let r = c.renameZellijAction("tab_next", to: "next-tab"); #expect(r) }
        #expect(c.zellijActions["tab_next"] == nil)
        #expect(c.zellijActions["next-tab"] == Presets.zellijActions["tab_next"])
        #expect(c.keyBars[0].pages[0].buttons.contains { $0.action == .zellij("next-tab") })
        #expect(c.gestureMaps[0].actions[.swipeLeft] == .zellij("next-tab"))
        #expect(c.profiles[0].scroll.down == .zellij("next-tab"))
        #expect(c.validate().filter { $0.severity == .error }.isEmpty)

        // Refused: taken, invalid, missing.
        let before = c
        do { let r = c.renameZellijAction("next-tab", to: "tab_prev"); #expect(!r) }
        do { let r = c.renameZellijAction("next-tab", to: "has space"); #expect(!r) }
        do { let r = c.renameZellijAction("next-tab", to: ""); #expect(!r) }
        do { let r = c.renameZellijAction("missing", to: "x"); #expect(!r) }
        #expect(c == before)
        do { let r = c.renameZellijAction("next-tab", to: "next-tab"); #expect(r) }
    }

    // MARK: Reordering

    @Test func listMoveFollowsOnMoveSemantics() {
        func moved(_ from: [Int], _ to: Int) -> String {
            var items = Array("abcde")
            ListMove.move(&items, fromOffsets: from, toOffset: to)
            return String(items)
        }
        #expect(moved([0], 2) == "bacde")
        #expect(moved([0], 5) == "bcdea")
        #expect(moved([4], 0) == "eabcd")
        #expect(moved([2], 2) == "abcde")
        #expect(moved([2], 3) == "abcde")
        #expect(moved([1, 3], 0) == "bdace")
        #expect(moved([0, 1], 4) == "cdabe")
        #expect(moved([0, 4], 2) == "baecd")
        #expect(moved([9], 0) == "abcde")
        #expect(moved([0], 99) == "bcdea")
        #expect(moved([], 3) == "abcde")
    }

    @Test func buttonsMoveWithinAndAcrossPages() {
        var bar = KeyBar(id: "b", name: "B", pages: [
            KeyBarPage(name: "One", buttons: [KeyBarButton("a", .key("a")), KeyBarButton("b", .key("b")), KeyBarButton("c", .key("c"))]),
            KeyBarPage(name: "Two", buttons: [KeyBarButton("x", .key("x"))]),
        ])
        func labels(_ page: Int) -> String { bar.pages[page].buttons.map(\.label).joined() }

        bar.moveButtons(inPage: 0, fromOffsets: [0], toOffset: 3)
        #expect(labels(0) == "bca")
        bar.moveButton(fromPage: 0, index: 0, toPage: 1)
        #expect(labels(0) == "ca")
        #expect(labels(1) == "xb")
        bar.moveButton(fromPage: 1, index: 1, toPage: 0, toIndex: 0)
        #expect(labels(0) == "bca")
        #expect(labels(1) == "x")
        bar.moveButton(fromPage: 0, index: 2, toPage: 0, toIndex: 0)
        #expect(labels(0) == "abc")
        // Out of range: nothing happens.
        let before = bar
        bar.moveButton(fromPage: 0, index: 9, toPage: 1)
        bar.moveButton(fromPage: 5, index: 0, toPage: 1)
        bar.moveButtons(inPage: 7, fromOffsets: [0], toOffset: 1)
        #expect(bar == before)

        do { let r = bar.addPage(); #expect(r == 2) }
        #expect(bar.pages[2].name == "Page 3")
        do { let r = bar.addButton(KeyBarButton("p", .paste), toPage: 2); #expect(r == 0) }
        do { let r = bar.addButton(KeyBarButton("p", .paste), toPage: 9); #expect(r == nil) }
        bar.movePages(fromOffsets: [2], toOffset: 0)
        #expect(bar.pages.map(\.name) == ["Page 3", "One", "Two"])
        bar.removeButtons(inPage: 1, atOffsets: [0, 2, 8])
        #expect(labels(1) == "b")
        bar.removePage(at: 0)
        bar.removePage(at: 9)
        #expect(bar.pages.map(\.name) == ["One", "Two"])
    }

    @Test func buttonMovesKeepUnknownKeys() throws {
        var c = try load(UnknownKeysTests.text).configuration
        c.keyBars[0].addPage()
        c.keyBars[0].moveButton(fromPage: 0, index: 0, toPage: 1)
        let button = c.keyBars[0].pages[1].buttons[0]
        #expect(button.extra["future_button"] == .string("b"))
        #expect(c.keyBars[0].pages[0].extra["future_page"] == .string("pg"))
    }

    @Test func slugsAndUniqueIDs() {
        #expect(Configuration.slug("My Key Bar!", fallback: "keybar") == "my-key-bar")
        #expect(Configuration.slug("  ", fallback: "keybar") == "keybar")
        #expect(Configuration.slug("Ünï_1", fallback: "x") == "n-_1")
        #expect(Configuration.uniqueID("a", existing: ["b"]) == "a")
        #expect(Configuration.uniqueID("a", existing: ["a", "a-2"]) == "a-3")
        #expect(Configuration.isUsableID("ok_1-2"))
        #expect(!Configuration.isUsableID("no way"))
    }
}
