import MoshammerConfig
import SessionKit
import TerminalCore
import Testing

/// The terminal's ⋯ menu as a session shows it (ADR 0018): which items appear in which
/// state, the button, and what an open session takes over when the menu is edited.
@Suite struct TerminalMenuModelTests {
    private func model(_ menu: TerminalMenu = Presets.defaultMenu, zellij: [String: Action] = Presets.zellijActions)
        -> (model: TerminalMenuModel, issues: [ConfigIssue])
    {
        var issues: [ConfigIssue] = []
        let model = TerminalMenuModel(menu: menu, zellijActions: zellij, path: "menus.\(menu.id)", issues: &issues)
        return (model, issues)
    }

    private func titles(_ entries: [TerminalMenuEntry]) -> [String] {
        entries.map { $0.isDivider ? "—" : $0.title }
    }

    private func defaultTitles(_ state: TerminalMenuState) -> [String] {
        titles(model().model.entries(for: state))
    }

    private let a = SessionID(rawValue: 1)
    private let b = SessionID(rawValue: 2)

    // MARK: The default menu is the old hard-coded one

    @Test func theDefaultMenuOfAConnectedSingleSession() {
        let entries = model().model.entries(for: TerminalMenuState())
        #expect(titles(entries) == [
            "Sessions…", "Hosts", "—", "Select text", "—", "Debug HUD", "Scroll", "—",
            "Appearance…", "Larger text (13 pt)", "Smaller text", "—", "Close session",
        ])
        let symbols: [String?] = [
            "rectangle.stack", "house", nil, "selection.pin.in.out", nil, nil, nil, nil, "paintpalette", nil, nil, nil, nil,
        ]
        #expect(entries.map(\.symbol) == symbols)
        #expect(entries.allSatisfy { $0.isEnabled })
        #expect(entries.filter(\.isDestructive).map(\.title) == ["Close session"])
        #expect(entries[0].kind == .button(.builtin(.sessions)))
        #expect(entries[5].kind == .toggle(.builtin(.debugHUD), isOn: false))
        #expect(entries[6].kind == .scrollPicker(options: [.wheel, .scrollback], selected: .wheel))
        #expect(entries[12].kind == .button(.builtin(.closeSession)))
        // Five sections, as before.
        #expect(TerminalMenuEntry.sections(entries).map(\.count) == [2, 1, 2, 3, 1])
        #expect(model().issues.isEmpty)
    }

    @Test func otherSessionsAreListedBetweenSessionsAndHosts() {
        let state = TerminalMenuState(otherSessions: [
            .init(id: a, name: "Dev box", stateLabel: "Connected"),
            .init(id: b, name: "Pi", stateLabel: "Reconnecting…", hasBadge: true),
        ])
        let entries = model().model.entries(for: state)
        #expect(titles(entries).prefix(5) == ["Sessions…", "Dev box", "Pi •", "Hosts", "—"])
        #expect(entries[1].kind == .button(.switchSession(a)))
        #expect(entries[1].symbol == "arrow.right.circle")
        #expect(entries[1].accessibilityLabel == "Switch to Dev box, Connected")
        #expect(entries[2].accessibilityLabel == "Switch to Pi, Reconnecting…, new activity")
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func reconnectShowsWhileNotConnectedAndRetryMoshOnTheFallback() {
        #expect(defaultTitles(TerminalMenuState(isConnected: false)).suffix(3) == ["—", "Reconnect now", "Close session"])
        #expect(defaultTitles(TerminalMenuState(runsOverMoshFallback: true)).suffix(3) == ["—", "Retry Mosh", "Close session"])
        #expect(defaultTitles(TerminalMenuState(isConnected: false, runsOverMoshFallback: true)).suffix(4)
            == ["—", "Reconnect now", "Retry Mosh", "Close session"])
    }

    @Test func scrollKeysTheHUDAndTheTextSize() {
        let state = TerminalMenuState(
            showsHUD: true, scroll: .keys, hasScrollKeys: true, fontSizeLabel: "15.5 pt", themeNameForOwnFontSize: "Dracula")
        let entries = model().model.entries(for: state)
        #expect(entries.first { $0.title == "Scroll" }?.kind
            == .scrollPicker(options: [.wheel, .keys, .scrollback], selected: .keys))
        #expect(entries.first { $0.title == "Debug HUD" }?.kind == .toggle(.builtin(.debugHUD), isOn: true))
        #expect(titles(entries).contains("Larger text (15.5 pt)"))
        #expect(titles(entries).contains("Save size to theme “Dracula”"))
        #expect(!defaultTitles(TerminalMenuState()).contains { $0.hasPrefix("Save size") })
        #expect(TerminalMenuScrollOption.allCases.map(\.title) == ["Wheel events (Zellij)", "Scroll keys (profile)", "Local scrollback"])
    }

    // MARK: The other built-ins

    @Test func keyboardPasteAndSyncCheckFollowTheirRules() {
        let menu = TerminalMenu(id: "m", name: "M", items: [.builtin(.keyboardToggle), .builtin(.paste), .builtin(.configSyncCheck)])
        let model = model(menu).model
        var entries = model.entries(for: TerminalMenuState())
        #expect(titles(entries) == ["Show keyboard", "Paste"])
        #expect(entries.map { $0.symbol ?? "" } == ["keyboard", "doc.on.clipboard"])
        entries = model.entries(for: TerminalMenuState(isConnected: false, keyboardShown: true, syncConfigured: true))
        #expect(titles(entries) == ["Hide keyboard", "Paste", "Check config sync"])
        #expect(entries.map(\.isEnabled) == [true, false, true])
        #expect(entries[2].kind == .button(.builtin(.configSyncCheck)))
    }

    @Test func everyBuiltinResolvesAndDocumentsItself() {
        let state = TerminalMenuState(
            isConnected: false, runsOverMoshFallback: true, otherSessions: [.init(id: a, name: "A", stateLabel: "Connected")],
            themeNameForOwnFontSize: "T", syncConfigured: true)
        for builtin in MenuBuiltin.allCases {
            #expect(!builtin.title.isEmpty && !builtin.explanation.isEmpty && !builtin.availability.isEmpty)
            let menu = TerminalMenu(id: "m", name: "M", items: [.builtin(.hosts), .builtin(builtin), .builtin(.hosts)])
            let entries = model(menu).model.entries(for: state)
            #expect(entries.count == 3, "\(builtin.rawValue) shows nothing when it applies")
        }
    }

    // MARK: Dividers

    @Test func dividersOnlySeparateGroupsThatShowSomething() {
        let menu = TerminalMenu(id: "m", name: "M", items: [
            .divider, .builtin(.reconnect), .divider, .divider, .builtin(.hosts), .divider, .builtin(.retryMosh), .divider,
            .builtin(.saveSizeToTheme), .divider,
        ])
        #expect(titles(model(menu).model.entries(for: TerminalMenuState())) == ["Hosts"])
        #expect(titles(model(menu).model.entries(for: TerminalMenuState(isConnected: false, runsOverMoshFallback: true)))
            == ["Reconnect now", "—", "Hosts", "—", "Retry Mosh"])
        let empty = TerminalMenu(id: "m", name: "M", items: [.divider, .builtin(.reconnect)])
        #expect(model(empty).model.entries(for: TerminalMenuState()).isEmpty)
        #expect(TerminalMenuEntry.sections([]).isEmpty)
    }

    // MARK: Custom entries and submenus

    @Test func customEntriesRunTheirActionLikeAKeyBarButton() {
        let menu = TerminalMenu(id: "m", name: "M", items: [
            .action("git status", .text("git status", enter: true), symbol: "terminal"),
            .action("New tab", .zellij("new_tab")),
            .action("Sessions", .openSessionPicker, symbol: ""),
            .action("Next", .switchSession(.next)),
            .action("Mic", .voice),
        ])
        let (model, issues) = model(menu)
        #expect(issues.isEmpty)
        let entries = model.entries(for: TerminalMenuState())
        #expect(titles(entries) == ["git status", "New tab", "Sessions", "Next", "Mic"])
        #expect(entries[0].kind == .button(.action(.text("git status", enter: true))))
        #expect(entries[0].symbol == "terminal")
        #expect(entries[2].symbol == nil)
        // The Zellij reference is resolved, exactly as on the key bar.
        var keyBarIssues: [ConfigIssue] = []
        let bar = KeyBarModel(
            keyBar: KeyBar(id: "b", name: "B", pages: [KeyBarPage(buttons: [KeyBarButton("New tab", .zellij("new_tab"))])]),
            zellijActions: Presets.zellijActions, issues: &keyBarIssues)
        #expect(entries[1].kind == .button(.action(bar.pages[0].items[0].action!)))
        #expect(entries[1].kind == .button(.action(.sequence([.key(KeyEvent("t", modifiers: .control)), .key(KeyEvent("n"))]))))
        #expect(entries.allSatisfy { $0.isEnabled })

        // Without a connection, entries that send input are disabled; session actions still work.
        let offline = model.entries(for: TerminalMenuState(isConnected: false))
        #expect(offline.map(\.isEnabled) == [false, false, true, true, true])
    }

    @Test func aSubmenuHoldsEntriesAndBuiltinsAndVanishesWhenEmpty() {
        let menu = TerminalMenu(id: "m", name: "M", items: [
            .builtin(.hosts),
            .submenu("Zellij", symbol: "square.split.2x1", [
                .action("New tab", .zellij("new_tab")), .divider, .builtin(.scrollMode), .builtin(.sessionList),
            ]),
            .submenu("Connection", [.builtin(.reconnect), .divider, .builtin(.retryMosh)]),
        ])
        let (model, issues) = model(menu)
        #expect(issues.isEmpty)
        var entries = model.entries(for: TerminalMenuState(otherSessions: [.init(id: a, name: "A", stateLabel: "Connected")]))
        #expect(titles(entries) == ["Hosts", "Zellij"])
        guard case .submenu(let children) = entries[1].kind else {
            Issue.record("not a submenu")
            return
        }
        #expect(entries[1].symbol == "square.split.2x1")
        #expect(titles(children) == ["New tab", "—", "Scroll", "A"])
        #expect(children.map(\.id) == ["1.0", "1.1", "1.2", "1.3.session-1"])

        entries = model.entries(for: TerminalMenuState(isConnected: false))
        #expect(titles(entries) == ["Hosts", "Zellij", "Connection"])
        if case .submenu(let connection) = entries[2].kind { #expect(titles(connection) == ["Reconnect now"]) }
    }

    @Test func entriesThatCannotBeUsedAreLeftOutWithAnIssue() {
        let menu = TerminalMenu(id: "m", name: "M", items: [
            .action("ok", .key("a")),
            .action("pad", .dpad),
            .action("ctrl", .modifier(.ctrl)),
            .action("menu", .openMenu),
            .action("gone", .zellij("nope")),
            .action("", .key("b")),
            .submenu("s", [.submenu("nested", [.builtin(.hosts)]), .action("bad", .key("nokey"))]),
        ])
        let (model, issues) = model(menu)
        #expect(issues.map(\.path) == [
            "menus.m.items[1].action", "menus.m.items[2].action", "menus.m.items[3].action", "menus.m.items[4].action",
            "menus.m.items[6].items[0]", "menus.m.items[6].items[1].action",
        ])
        #expect(titles(model.entries(for: TerminalMenuState())) == ["ok", "?"])
    }

    // MARK: The button

    @Test func theButtonFollowsTheMenu() {
        let menu = TerminalMenu(
            id: "m", name: "M", items: [.builtin(.hosts)], buttonPosition: .bottomLeft, buttonOpacity: 0.3, buttonStyle: .minimal)
        #expect(model(menu).model.button == TerminalMenuButton(position: .bottomLeft, opacity: 0.3, style: .minimal))
        #expect(model().model.button == TerminalMenuButton(position: .topRight, opacity: 0.45, style: .floating))
        // Out-of-range values from a file that slipped past validation are clamped.
        var odd = menu
        odd.buttonOpacity = 7
        #expect(model(odd).model.button.opacity == 1)
        odd.buttonOpacity = -1
        #expect(model(odd).model.button.opacity == 0.2)
    }

    private func plan(_ change: (inout Configuration) -> Void) -> SessionInputPlan {
        var config = Presets.defaultConfiguration
        config.profiles = [Profile(id: "dev", name: "Dev box", host: "h", user: "u")]
        change(&config)
        return SessionProfile(profile: config.profiles[0], configuration: config).inputPlan
    }

    @Test func aHiddenButtonStaysHiddenOnlyWithAWayToOpenTheMenu() {
        // Hidden without any `open_menu`: shown at the top right, so nobody is locked out.
        let locked = plan { $0.menus[0].buttonPosition = .hidden }
        #expect(locked.menu.button.isHidden)
        #expect(!locked.menuOpensWithoutButton)
        #expect(locked.menuButton.position == .topRight)
        #expect(locked.menuButton.opacity == locked.menu.button.opacity)

        let key = plan {
            $0.menus[0].buttonPosition = .hidden
            $0.keyBars[0].pages[1].buttons.append(KeyBarButton("Menu", .openMenu, symbol: "ellipsis"))
        }
        #expect(key.menuOpensWithoutButton)
        #expect(key.menuButton.isHidden)
        #expect(key.keyBar.pages[1].items.last?.action == .openMenu)

        let gesture = plan {
            $0.menus[0].buttonPosition = .hidden
            $0.gestureMaps[0][.twoFingerTap] = .openMenu
        }
        #expect(gesture.menuButton.isHidden)
        #expect(gesture.gestures[.twoFingerTap] == .openMenu)

        let sequence = plan {
            $0.menus[0].buttonPosition = .hidden
            $0.gestureMaps[0][.doubleTap] = .sequence([.key("esc"), .openMenu])
        }
        #expect(sequence.menuButton.isHidden)

        // A visible button is never moved.
        #expect(plan { $0.menus[0].buttonPosition = .bottomRight }.menuButton.position == .bottomRight)
    }

    @Test func aProfileWithoutMenusInTheFileGetsTheBuiltInDefault() {
        let old = plan { $0.menus = [] }
        #expect(old.menu == model().model)
        #expect(old.menuButton == TerminalMenuButton())
        let named = plan {
            $0.menus.append(Presets.compactMenu)
            $0.profiles[0].menu = "compact"
        }
        #expect(named.menu.button.style == .minimal)
        #expect(named.menu.items.count == Presets.compactMenu.items.count)
    }

    // MARK: open_menu as an action

    @Test func openMenuGoesThroughTheInputController() {
        var issues: [ConfigIssue] = []
        #expect(ActionMapping.terminalAction(for: .openMenu, path: "x", issues: &issues) == .openMenu)
        #expect(issues.isEmpty)
        #expect(TerminalAction.openMenu.opensMenu)
        #expect(TerminalAction.sequence([.key(KeyEvent(.escape)), .openMenu]).opensMenu)
        #expect(!TerminalAction.openSessionPicker.opensMenu)
        let spoken = KeyBarAccessibility.describe(.openMenu, visibleLabel: "⋯")
        #expect(spoken.label == "Terminal options")
        #expect(spoken.hint == "Opens the terminal's menu")
    }
}

/// Menu edits reach open sessions (ADR 0013, Changes; ADR 0018).
@Suite struct TerminalMenuRefreshTests {
    private func baseConfig() -> Configuration {
        var config = Presets.defaultConfiguration
        config.menus.append(Presets.compactMenu)
        config.profiles = [
            Profile(id: "dev", name: "Dev box", host: "dev.example.com", user: "alice"),
            Profile(id: "pi", name: "Pi", host: "10.0.0.5", user: "pi", menu: "compact"),
        ]
        return config
    }

    private func refresh(_ change: (inout Configuration) -> Void, profile: String = "dev") -> SessionSettingsRefresh {
        let config = baseConfig()
        var changed = config
        change(&changed)
        return SessionSettingsRefresh(
            current: SessionProfile(profile: config.profile(id: profile)!, configuration: config), configuration: changed)
    }

    @Test func anEditedMenuIsAMenuUpdate() {
        var result = refresh { $0.menus[0].items.insert(.action("gs", .text("git status", enter: true)), at: 0) }
        #expect(result.updates == [.menu])
        #expect(result.input.menu.items.first == .action(label: "gs", symbol: nil, action: .text("git status", enter: true)))
        #expect(result.settings.menu.items.count == Presets.defaultMenu.items.count + 1)

        result = refresh { $0.menus[0].items.removeLast() }
        #expect(result.updates == [.menu])
        result = refresh { $0.menus[0].items.swapAt(0, 2) }
        #expect(result.updates == [.menu])
        result = refresh { $0.menus[0].buttonPosition = .topLeft }
        #expect(result.updates == [.menu])
        #expect(result.input.menuButton.position == .topLeft)
        result = refresh { $0.menus[0].buttonOpacity = 0.9 }
        #expect(result.updates == [.menu])
        result = refresh { $0.menus[0].buttonStyle = .minimal }
        #expect(result.updates == [.menu])
    }

    @Test func whatTheSessionDoesNotShowChangesNothing() {
        // Another host's menu, a rename, and a menu nobody uses.
        var result = refresh {
            $0.menus[1].items.removeFirst()
            $0.menus[0].name = "Standard"
            $0.menus.append(TerminalMenu(id: "x", name: "X", items: [.builtin(.hosts)]))
        }
        #expect(result.updates.isEmpty)
        // Writing the built-in default menu into the file, or taking it out, is no change.
        result = refresh { $0.menus.removeFirst() }
        #expect(result.updates.isEmpty)
        result = refresh { $0.profiles[0].menu = "default" }
        #expect(result.updates.isEmpty)
    }

    @Test func pointingTheHostAtAnotherMenuAndDeletingItsMenu() {
        var result = refresh { $0.profiles[0].menu = "compact" }
        #expect(result.updates == [.menu])
        #expect(result.input.menu.button.style == .minimal)
        // The other host's menu is deleted (possible in a hand-built model only): the built-in default.
        result = refresh({ $0.menus.removeLast() }, profile: "pi")
        #expect(result.updates == [.menu])
        #expect(result.settings.menu == Presets.defaultMenu)
    }

    @Test func aZellijActionAMenuEntryUsesFollows() {
        var base = baseConfig()
        base.zellijActions["mine"] = .key("m", ctrl: true)
        base.menus[0].items.append(.action("New tab", .zellij("mine")))
        var changed = base
        changed.zellijActions["mine"] = .key("n", alt: true)
        let result = SessionSettingsRefresh(
            current: SessionProfile(profile: base.profiles[0], configuration: base), configuration: changed)
        #expect(result.updates == [.menu])
        #expect(result.input.menu.items.last == .action(label: "New tab", symbol: nil, action: .key(KeyEvent("n", modifiers: .alt))))
    }

    @Test func hidingTheButtonAppliesOnceAKeyOpensTheMenu() {
        // Hidden without a way in: the button stays where it was, so nothing changes on screen…
        var result = refresh { $0.menus[0].buttonPosition = .hidden }
        #expect(result.updates == [.menu])
        #expect(result.input.menuButton.position == .topRight)
        // …and with an `open_menu` key the key bar and the menu both change.
        result = refresh {
            $0.menus[0].buttonPosition = .hidden
            $0.keyBars[0].pages[0].buttons.append(KeyBarButton("Menu", .openMenu))
        }
        #expect(result.updates == [.keyBar, .menu])
        #expect(result.input.menuButton.isHidden)

        // The key goes away again while the menu stays hidden: the button comes back.
        var hidden = baseConfig()
        hidden.menus[0].buttonPosition = .hidden
        hidden.gestureMaps[0][.twoFingerTap] = .openMenu
        var without = hidden
        without.gestureMaps[0][.twoFingerTap] = nil
        let back = SessionSettingsRefresh(
            current: SessionProfile(profile: hidden.profiles[0], configuration: hidden), configuration: without)
        #expect(back.updates == [.gestures, .menu])
        #expect(back.input.menuButton.position == .topRight)
    }

    @Test func aMenuEntryThatCannotBeUsedIsReportedOnce() {
        let result = refresh { $0.menus[0].items.append(.action("bad", .key("nokey"))) }
        #expect(result.updates.isEmpty)   // the entry is left out, so the menu is as before
        #expect(result.issueSummary?.contains("menus.default.items[17].action") == true)
    }
}
