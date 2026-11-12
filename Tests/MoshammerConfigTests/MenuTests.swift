import Testing
@testable import MoshammerConfig

/// Terminal menus (`[[menus]]`, ADR 0018): the file format, validation, the default preset,
/// the editor's operations, import/export and the change summary.
@Suite struct MenuTests {
    static let menu = #"""
    [[menus]]
    id = "work"
    name = "Work"
    button_position = "bottom_left"
    button_opacity = 0.3
    button_style = "minimal"
    items = [
      "sessions",
      { builtin = "hosts" },
      "divider",
      { label = "git status", symbol = "terminal", action = { text = "git status", enter = true } },
      { label = "Zellij", items = [{ label = "New tab", action = { zellij = "new_tab" } }, "paste"] },
      "close_session",
    ]
    """#

    private func config(_ extra: String = MenuTests.menu) throws -> Configuration {
        try load(defaultTOML(appending: sampleProfileTOML + "\n" + extra)).configuration
    }

    private func errors(_ c: Configuration) -> [ConfigIssue] { c.validate().filter { $0.severity == .error } }
    private func warnings(_ c: Configuration) -> [ConfigIssue] { c.validate().filter { $0.severity == .warning } }

    private func withProfile(_ change: (inout Configuration) -> Void) -> Configuration {
        var c = Presets.defaultConfiguration
        c.profiles = [Profile(id: "dev", name: "Dev box", host: "h", user: "u")]
        change(&c)
        return c
    }

    // MARK: Format

    @Test func everyItemFormRoundTrips() throws {
        let loaded = try load(defaultTOML(appending: Self.menu))
        #expect(loaded.warnings.isEmpty)
        let menu = try #require(loaded.configuration.menu(id: "work"))
        #expect(menu == TerminalMenu(
            id: "work", name: "Work",
            items: [
                .builtin(.sessions), .builtin(.hosts), .divider,
                .action("git status", .text("git status", enter: true), symbol: "terminal"),
                .submenu("Zellij", [.action("New tab", .zellij("new_tab")), .builtin(.paste)]),
                .builtin(.closeSession),
            ],
            buttonPosition: .bottomLeft, buttonOpacity: 0.3, buttonStyle: .minimal))

        let saved = ConfigCodec.encode(loaded.configuration)
        // Built-ins are written as plain strings; entries and submenus inline, on one line each.
        #expect(saved.contains(#"  "sessions","#))
        #expect(saved.contains(#"  "hosts","#))
        #expect(saved.contains(#"  { action = { enter = true, text = "git status" }, label = "git status", symbol = "terminal" },"#))
        #expect(saved.contains(#"  { items = [{ action = { zellij = "new_tab" }, label = "New tab" }, "paste"], label = "Zellij" },"#))
        #expect(!saved.contains("[[menus.items]]"))
        #expect(try ConfigCodec.decode(saved).configuration == loaded.configuration)
        #expect(ConfigCodec.encode(try ConfigCodec.decode(saved).configuration) == saved)
        // Additive: the schema version did not move.
        #expect(Configuration.schemaVersion == 1)
    }

    @Test func aMenuOfEntriesOnlyStaysInline() throws {
        var c = Presets.defaultConfiguration
        c.menus = [TerminalMenu(id: "m", name: "M", items: [.action("a", .key("a")), .action("b", .key("b"))])]
        let saved = ConfigCodec.encode(c)
        #expect(!saved.contains("[[menus.items]]"))
        #expect(try ConfigCodec.decode(saved).configuration == c)
    }

    @Test func buttonKeysAreWrittenOnlyWhenTheyDifferFromTheDefaults() throws {
        let saved = ConfigCodec.encode(Presets.defaultConfiguration)
        #expect(!saved.contains("button_"))
        var c = Presets.defaultConfiguration
        c.menus[0].buttonPosition = .hidden
        c.menus[0].buttonOpacity = 1
        c.menus[0].buttonStyle = .minimal
        let changed = ConfigCodec.encode(c)
        #expect(changed.contains(#"button_position = "hidden""#))
        #expect(changed.contains("button_opacity = 1.0"))
        #expect(changed.contains(#"button_style = "minimal""#))
        // An integer is accepted for the opacity.
        let integer = changed.replacingOccurrences(of: "button_opacity = 1.0", with: "button_opacity = 1")
        #expect(try ConfigCodec.decode(integer).configuration.menus[0].buttonOpacity == 1)
    }

    @Test func unknownKeysOfMenusAndItemsAreKept() throws {
        let text = defaultTOML(appending: #"""
        [[menus]]
        id = "x"
        future = 1
        items = [{ builtin = "hosts", note = "n" }, { label = "a", action = { key = "a" }, tint = "red" }]
        """#)
        let loaded = try load(text)
        #expect(Set(loaded.warnings.map(\.path)) == ["menus[1].future", "menus[1].items[0].note", "menus[1].items[1].tint"])
        let saved = ConfigCodec.encode(loaded.configuration)
        #expect(saved.contains(#"{ builtin = "hosts", note = "n" }"#))
        #expect(saved.contains(#"tint = "red""#))
        #expect(saved.contains("future = 1"))
        #expect(try ConfigCodec.decode(saved).configuration == loaded.configuration)
    }

    @Test func aFileWithoutMenusBehavesAsBeforeAndStaysByteIdentical() throws {
        var old = Presets.defaultConfiguration
        old.menus = []
        old.profiles = [Profile(id: "dev", name: "Dev box", host: "h", user: "u")]
        let text = ConfigCodec.encode(old)
        #expect(!text.contains("menu"))
        let loaded = try load(text)
        #expect(loaded.warnings.isEmpty)
        #expect(ConfigCodec.encode(loaded.configuration) == text)
        #expect(loaded.configuration.profiles[0].menu == nil)
        #expect(loaded.configuration.menu(for: loaded.configuration.profiles[0]) == Presets.defaultMenu)
    }

    // MARK: Default preset

    @Test func theDefaultMenuIsTheMenuFromBeforeMenusWereConfigurable() {
        // TerminalScreen's hard-coded menu: five sections, in this order.
        #expect(Presets.defaultMenu.items == [
            .builtin(.sessions), .builtin(.sessionList), .builtin(.hosts), .divider,
            .builtin(.selectText), .divider,
            .builtin(.debugHUD), .builtin(.scrollMode), .divider,
            .builtin(.appearance), .builtin(.textLarger), .builtin(.textSmaller), .builtin(.saveSizeToTheme), .divider,
            .builtin(.reconnect), .builtin(.retryMosh), .builtin(.closeSession),
        ])
        #expect(Presets.defaultMenu.id == Presets.defaultMenuID)
        #expect(Presets.defaultMenu.buttonPosition == .topRight)
        #expect(Presets.defaultMenu.buttonStyle == .floating)
        #expect(Presets.defaultMenu.buttonOpacity == TerminalMenu.defaultButtonOpacity)
        #expect(Presets.defaultConfiguration.menus == [Presets.defaultMenu])
        for preset in Presets.menuPresets {
            var c = Presets.defaultConfiguration
            c.menus = [preset]
            #expect(c.validate().isEmpty, "\(preset.id)")
        }
    }

    @Test func aProfileUsesItsMenuOrTheDefaultOne() throws {
        var c = try config()
        #expect(c.menu(for: c.profiles[0]) == Presets.defaultMenu)
        c.profiles[0].menu = "work"
        #expect(c.menu(for: c.profiles[0]).id == "work")
        #expect(ConfigCodec.encode(c).contains(#"menu = "work""#))
        // An edited `default` entry is what hosts without `menu` show.
        c.menus[0].items = [.builtin(.hosts)]
        #expect(c.menu(for: c.profiles[1]).items == [.builtin(.hosts)])
        // Without it: the built-in one, also for an explicit `menu = "default"`.
        c.menus.removeFirst()
        c.profiles[1].menu = "default"
        #expect(c.menu(for: c.profiles[1]) == Presets.defaultMenu)
        #expect(errors(c).isEmpty)
    }

    // MARK: Validation

    @Test func anUnknownBuiltinNameListsTheAllowedOnes() {
        let found = issues(defaultTOML(appending: "[[menus]]\nid = \"x\"\nitems = [\"sessions\", \"sesions\", { builtin = \"nope\" }]\n"))
        #expect(errorPaths(found) == ["menus[1].items[1]", "menus[1].items[2].builtin"])
        for issue in found.filter({ $0.severity == .error }) {
            for name in MenuBuiltin.allCases.map(\.rawValue) { #expect(issue.message.contains(name)) }
        }
        #expect(found[0].message.contains("unknown menu item \"sesions\""))
    }

    @Test func malformedItemsAreReportedWithTheirPaths() {
        let text = defaultTOML(appending: #"""
        [[menus]]
        id = "x"
        items = [
          1,
          { label = "nothing" },
          { label = "both", action = "paste", items = [] },
          { action = "paste" },
          { label = "", action = "paste" },
          { label = "sym", symbol = "Not A Symbol", action = "paste" },
          { label = "bad", action = { key = "nope" } },
        ]
        """#)
        #expect(errorPaths(issues(text)) == [
            "menus[1].items[0]", "menus[1].items[1]", "menus[1].items[2]", "menus[1].items[3].label",
            "menus[1].items[4].label", "menus[1].items[5].symbol", "menus[1].items[6].action.key",
        ])
    }

    @Test func dpadStickyModifiersAndOpenMenuAreRejectedInAMenu() {
        for (action, word) in [(Action.dpad, "dpad"), (.modifier(.ctrl), "sticky modifier"), (.openMenu, "open_menu")] {
            let c = withProfile { $0.menus[0].items.append(.action("x", action)) }
            let found = errors(c)
            #expect(found.map(\.path) == ["menus[0].items[17].action"])
            #expect(found.first?.message.contains(word) == true)
            #expect(found.first?.message.contains("cannot be used in a menu") == true)
            // Also inside a submenu.
            let nested = withProfile { $0.menus[0].items.append(.submenu("s", [.action("x", action)])) }
            #expect(errors(nested).map(\.path) == ["menus[0].items[17].items[0].action"])
        }
        // The same actions are fine where they belong.
        let ok = withProfile {
            $0.keyBars[0].pages[0].buttons.append(KeyBarButton("Menu", .openMenu, symbol: "ellipsis"))
            $0.gestureMaps[0][.twoFingerTap] = .openMenu
        }
        #expect(errors(ok).isEmpty)
        // Not in [zellij_actions]: that is input for Zellij.
        let zellij = withProfile { $0.zellijActions["m"] = .openMenu }
        #expect(errors(zellij).map(\.path) == ["zellij_actions.m"])
    }

    @Test func submenusAreOneLevelDeep() throws {
        let nested = withProfile {
            $0.menus[0].items.append(.submenu("a", [.builtin(.hosts), .submenu("b", [.builtin(.paste)])]))
        }
        #expect(errors(nested) == [ConfigIssue(.error, path: "menus[0].items[17].items[1]", Configuration.submenuNesting)])
        // The file form reports the same.
        let text = defaultTOML(appending: "[[menus]]\nid = \"x\"\nitems = [{ label = \"a\", items = [{ label = \"b\", items = [\"paste\"] }] }]\n")
        #expect(errorPaths(issues(text)) == ["menus[1].items[0].items[0]"])
        // An empty submenu or menu is only a warning.
        let empty = withProfile { $0.menus[0].items = [.submenu("a", [])] }
        #expect(errors(empty).isEmpty)
        #expect(warnings(empty).map(\.path) == ["menus[0].items[0].items"])
        let none = withProfile { $0.menus[0].items = [] }
        #expect(warnings(none).map(\.path) == ["menus[0].items"])
    }

    @Test func buttonOpacityHasARange() {
        for bad in [0.0, 0.19, 1.01] {
            #expect(errors(withProfile { $0.menus[0].buttonOpacity = bad }).map(\.path) == ["menus[0].button_opacity"])
        }
        for good in [0.2, 0.65, 1.0] { #expect(errors(withProfile { $0.menus[0].buttonOpacity = good }).isEmpty) }
        let found = issues(defaultTOML(appending: "[[menus]]\nid = \"x\"\nbutton_position = \"middle\"\nbutton_style = \"huge\"\n"))
        #expect(errorPaths(found) == ["menus[1].button_position", "menus[1].button_style"])
        #expect(found[0].message.contains("top_right, top_left, bottom_right, bottom_left, hidden"))
    }

    @Test func aDanglingMenuReferenceIsAnErrorAndIdsAreChecked() {
        let dangling = withProfile { $0.profiles[0].menu = "nope" }
        #expect(errors(dangling) == [
            ConfigIssue(.error, path: "profiles[0].menu", "refers to menu \"nope\", which does not exist; available: default")
        ])
        let duplicate = withProfile { $0.menus.append(Presets.defaultMenu) }
        #expect(errors(duplicate).map(\.path) == ["menus[1].id"])
        let badID = withProfile { $0.menus.append(TerminalMenu(id: "my menu", name: "x", items: [.builtin(.hosts)])) }
        #expect(errors(badID).map(\.path) == ["menus[1].id"])
    }

    @Test func aHiddenButtonWithoutOpenMenuIsAWarning() {
        let hidden = withProfile { $0.menus[0].buttonPosition = .hidden }
        #expect(errors(hidden).isEmpty)
        let found = warnings(hidden)
        #expect(found.map(\.path) == ["profiles[0].menu"])
        #expect(found[0].message.contains("\"open_menu\""))
        #expect(found[0].message.contains("the button is shown at the top right anyway"))
        #expect(!hidden.canOpenMenuWithoutButton(hidden.profiles[0]))

        // A key bar button, a step of a sequence, or a gesture makes it reachable.
        let key = withProfile {
            $0.menus[0].buttonPosition = .hidden
            $0.keyBars[0].pages[1].buttons.append(KeyBarButton("Menu", .openMenu))
        }
        #expect(key.validate().isEmpty)
        let gesture = withProfile {
            $0.menus[0].buttonPosition = .hidden
            $0.gestureMaps[0][.twoFingerTap] = .sequence([.openMenu])
        }
        #expect(gesture.validate().isEmpty)
        #expect(gesture.canOpenMenuWithoutButton(gesture.profiles[0]))

        // A hidden menu nobody uses warns nobody.
        let unused = withProfile {
            $0.menus.append(TerminalMenu(id: "h", name: "H", items: [.builtin(.hosts)], buttonPosition: .hidden))
        }
        #expect(unused.validate().isEmpty)
        // It is the host's key bar that counts, not just any.
        let other = withProfile {
            $0.menus[0].buttonPosition = .hidden
            var bar = Presets.plainShellKeyBar
            bar.pages[0].buttons.append(KeyBarButton("Menu", .openMenu))
            $0.keyBars.append(bar)
        }
        #expect(warnings(other).map(\.path) == ["profiles[0].menu"])
    }

    // MARK: Editing

    @Test func usersDeleteGuardDuplicateAndPreset() throws {
        var c = try config()
        c.profiles[0].menu = "work"
        #expect(c.ids(of: .menu) == ["default", "work"])
        #expect(c.profiles(using: .menu, id: "work").map(\.id) == ["devbox"])
        // Hosts without `menu` show `default`.
        #expect(c.profiles(using: .menu, id: "default").map(\.id) == ["pi"])
        #expect(c.deleteBlocker(.menu, id: "work") == "Used by Dev box. Give that host another menu first.")
        do { let r = c.delete(.menu, id: "work"); #expect(!r) }
        // `default` can always go: the built-in menu takes over.
        #expect(c.deleteBlocker(.menu, id: "default") == nil)
        do { let r = c.delete(.menu, id: "default"); #expect(r) }
        #expect(errors(c).isEmpty)
        #expect(c.menu(for: c.profiles[1]) == Presets.defaultMenu)

        do { let r = c.duplicate(.menu, id: "work"); #expect(r == "work-copy") }
        #expect(c.menu(id: "work-copy")?.name == "Work copy")
        #expect(c.menu(id: "work-copy")?.items == c.menu(id: "work")?.items)

        do { let r = c.addMenu(preset: Presets.defaultMenu); #expect(r == "default") }
        do { let r = c.addMenu(preset: Presets.defaultMenu); #expect(r == "default-2") }
        #expect(c.menu(id: "default-2")?.name == "Default 2")
        // A preset brings the Zellij actions its entries use.
        c.zellijActions["new_tab"] = nil
        var preset = Presets.compactMenu
        preset.items.append(.action("New tab", .zellij("new_tab")))
        c.menus.removeAll { $0.id == "work" || $0.id == "work-copy" }
        c.profiles[0].menu = nil
        c.addMenu(preset: preset)
        #expect(c.zellijActions["new_tab"] == Presets.zellijActions["new_tab"])
        #expect(errors(c).isEmpty)
    }

    @Test func zellijActionsUsedByAMenuAreGuardedAndRenamed() throws {
        var c = try config()
        #expect(c.zellijActionUsers("new_tab").contains("menu “Work”"))
        #expect(c.zellijDeleteBlocker("new_tab") != nil)
        do { let r = c.renameZellijAction("new_tab", to: "tab_new"); #expect(r) }
        #expect(c.menu(id: "work")?.items[4] == .submenu("Zellij", [.action("New tab", .zellij("tab_new")), .builtin(.paste)]))
        #expect(errors(c).isEmpty)
    }

    @Test func editorOperations() {
        var menu = TerminalMenu(id: "m", name: "M", items: [.builtin(.sessions), .builtin(.hosts), .builtin(.closeSession)])

        // Add a built-in, a custom entry and a submenu.
        #expect(menu.addItem(.builtin(.paste)) == MenuItemPath(3))
        #expect(menu.addItem(.action("gs", .text("git status", enter: true))) == MenuItemPath(4))
        #expect(menu.addSubmenu() == 5)
        #expect(menu.addSubmenu() == 6)
        #expect(menu.items[5].label == "Submenu")
        #expect(menu.items[6].label == "Submenu 2")
        #expect(menu.submenus.map(\.index) == [5, 6])

        // Into a submenu; never a submenu into a submenu, never into something else.
        #expect(menu.addItem(.builtin(.debugHUD), to: 5) == MenuItemPath(5, child: 0))
        #expect(menu.addItem(.action("x", .key("x")), to: 5) == MenuItemPath(5, child: 1))
        #expect(menu.addItem(.submenu("no", []), to: 5) == nil)
        #expect(menu.addItem(.builtin(.paste), to: 0) == nil)
        #expect(menu.addItem(.builtin(.paste), to: 99) == nil)
        #expect(menu.items(in: 5) == [.builtin(.debugHUD), .action("x", .key("x"))])
        #expect(menu.items(in: 0).isEmpty)

        // Read and replace by path.
        #expect(menu.item(at: MenuItemPath(4)) == .action("gs", .text("git status", enter: true)))
        #expect(menu.item(at: MenuItemPath(5, child: 1)) == .action("x", .key("x")))
        #expect(menu.item(at: MenuItemPath(5, child: 9)) == nil)
        menu.setItem(.action("y", .key("y")), at: MenuItemPath(5, child: 1))
        menu.setItem(.builtin(.selectText), at: MenuItemPath(3))
        menu.setItem(.builtin(.selectText), at: MenuItemPath(42))
        #expect(menu.items[3] == .builtin(.selectText))
        #expect(menu.items(in: 5)[1] == .action("y", .key("y")))

        // Drag reorder, at the top and inside a submenu.
        menu.moveItems(fromOffsets: [2], toOffset: 0)
        #expect(menu.items.prefix(3) == [.builtin(.closeSession), .builtin(.sessions), .builtin(.hosts)])
        menu.moveItems(in: 5, fromOffsets: [1], toOffset: 0)
        #expect(menu.items(in: 5) == [.action("y", .key("y")), .builtin(.debugHUD)])

        // Into a submenu and back out; the submenu's index follows when an item before it leaves.
        do { let r = menu.moveItem(at: MenuItemPath(0), toSubmenu: 5); #expect(r) }
        #expect(menu.items[4].label == "Submenu")
        #expect(menu.items(in: 4).last == .builtin(.closeSession))
        do { let r = menu.moveItem(at: MenuItemPath(4, child: 2), toSubmenu: nil); #expect(r) }
        #expect(menu.items.last == .builtin(.closeSession))
        do { let r = menu.moveItem(at: MenuItemPath(4, child: 0), toSubmenu: 5); #expect(r) }
        #expect(menu.items(in: 5) == [.action("y", .key("y"))])
        do { let r = menu.moveItem(at: MenuItemPath(5), toSubmenu: 4); #expect(!r) }   // a submenu
        do { let r = menu.moveItem(at: MenuItemPath(0), toSubmenu: nil); #expect(!r) }  // already there
        do { let r = menu.moveItem(at: MenuItemPath(0), toSubmenu: 0); #expect(!r) }    // not a submenu

        // Remove.
        menu.removeItems(in: 4, atOffsets: [0])
        #expect(menu.items(in: 4).isEmpty)
        menu.removeItems(atOffsets: [4, 5, 77])
        #expect(menu.items == [
            .builtin(.sessions), .builtin(.hosts), .builtin(.selectText), .action("gs", .text("git status", enter: true)),
            .builtin(.closeSession),
        ])

        var c = Presets.defaultConfiguration
        c.menus = [menu]
        #expect(c.validate().isEmpty)
    }

    @Test func menuEntriesOfferEveryActionKindButThree() {
        let kinds = ActionDraft.Kind.menuEntry
        #expect(!kinds.contains(.dpad) && !kinds.contains(.modifier) && !kinds.contains(.openMenu))
        #expect(kinds.count == ActionDraft.Kind.allCases.count - 3)
        #expect(ActionDraft.Kind.general.contains(.openMenu))
        #expect(ActionDraft.Kind.keyBarButton.contains(.openMenu))
        #expect(!ActionDraft.Kind.inputOnly.contains(.openMenu))
        #expect(ActionDraft(.openMenu).action == .openMenu)
        #expect(Action.openMenu.summary == "Open terminal menu")
    }

    // MARK: Import and export

    @Test func oneMenuExportsWithItsZellijActionsAndImportsAgain() throws {
        let c = try config()
        let snippet = try #require(c.exportMenu(id: "work"))
        #expect(snippet.contains("[[menus]]"))
        #expect(snippet.contains("new_tab = "))
        #expect(!snippet.contains("tab_next"))
        #expect(!snippet.contains("[app]"))
        #expect(c.exportMenu(id: "nope") == nil)
        #expect(ExportItem.menu("work").fileName == "moshammer-menu-work.toml")
        #expect(ExportItem.menu("work").text(in: c) == snippet)

        var target = Presets.defaultConfiguration
        target.zellijActions["new_tab"] = nil
        let result = try target.importing(snippet)
        #expect(result.changes == [
            ImportChange(kind: .zellijAction, id: "new_tab", outcome: .added),
            ImportChange(kind: .menu, id: "work", outcome: .added),
        ])
        #expect(result.configuration.menu(id: "work") == c.menu(id: "work"))

        // The same id with other content: renamed, and the import's hosts follow.
        var changed = c
        changed.profiles[0].menu = "work"
        changed.menus[1].items.removeLast()
        let again = try c.importing(ConfigCodec.encode(changed))
        #expect(again.changes.contains(ImportChange(kind: .menu, id: "work", outcome: .renamed(to: "work-2"))))
        #expect(again.changes.contains(ImportChange(kind: .menu, id: "default", outcome: .identical)))
        let preview = try c.previewImport(snippet)
        #expect(preview.lines.map(\.kindTitle).contains("Menu"))
    }

    // MARK: Change summary

    private func lines(_ old: Configuration, _ new: Configuration, _ group: String = "Menus") -> [String] {
        old.changes(to: new).groups.first { $0.title == group }?.lines.map(\.text) ?? []
    }

    @Test func menuChangesReadWell() throws {
        let old = try config()

        var new = old
        new.menus[1].items.insert(.action("gp", .text("git pull", enter: true)), at: 0)
        #expect(lines(old, new) == [#"Work (work): added "gp": types "git pull" + Enter"#])

        new = old
        new.menus[1].items.remove(at: 1)
        #expect(lines(old, new) == ["Work (work): removed Hosts (hosts)"])

        new = old
        new.menus[1].items.swapAt(0, 1)
        #expect(lines(old, new) == ["Work (work): moved Hosts (hosts)"])

        new = old
        new.menus[1].items[3] = .action("git status", .text("git status -sb", enter: true), symbol: "terminal")
        #expect(lines(old, new) == [#"Work (work): item "git status" now types "git status -sb" + Enter (was: types "git status" + Enter)"#])

        new = old
        new.menus[1].items[4] = .submenu("Zellij", [.action("New tab", .zellij("new_tab")), .builtin(.paste), .action("Scroll", .zellij("scroll_mode"))])
        #expect(lines(old, new) == [#"Work (work), submenu "Zellij": added "Scroll": runs Zellij action scroll_mode"#])

        new = old
        new.menus[1].items.remove(at: 2)
        #expect(lines(old, new) == ["Work (work): dividers changed"])

        new = old
        new.menus[1].buttonPosition = .hidden
        new.menus[1].buttonOpacity = 0.8
        new.menus[1].buttonStyle = .floating
        new.menus[1].name = "Job"
        #expect(lines(old, new) == [
            #"Job (work): name "Work" → "Job""#, "Job (work): button_position bottom_left → hidden",
            "Job (work): button_opacity 0.3 → 0.8", "Job (work): button_style minimal → floating",
        ])

        new = old
        new.menus.removeLast()
        new.menus.append(TerminalMenu(id: "tiny", name: "Tiny", items: [
            .builtin(.hosts), .action("ls", .text("ls", enter: true)), .submenu("More", [.action("top", .text("top", enter: true))]),
        ]))
        #expect(lines(old, new) == [
            "added Tiny (tiny): 3 items, button top_right, floating, opacity 0.45",
            #"Tiny (tiny): item "ls": types "ls" + Enter"#,
            #"Tiny (tiny): item submenu "More" (1 item)"#,
            #"Tiny (tiny), submenu "More": item "top": types "top" + Enter"#,
            "removed Work (work)",
        ])

        new = old
        new.profiles[0].menu = "work"
        #expect(lines(old, new, "Hosts") == [#"Dev box (devbox): menu the default → "work""#])
        #expect(Action.openMenu.readableDescription == "opens the terminal menu")
    }
}

/// The schema reference and the agent instructions cover menus.
struct MenuSchemaTests {
    @Test func referenceListsEveryBuiltinTheItemFormsAndOpenMenu() {
        let text = ConfigSchema.reference
        for builtin in MenuBuiltin.allCases {
            #expect(text.contains("  \"\(builtin.rawValue)\"  \(builtin.explanation) Shown: \(builtin.availability)."))
        }
        #expect(text.contains("[[menus]]"))
        #expect(text.contains("button_position: string (top_right | top_left | bottom_right | bottom_left | hidden), default \"top_right\""))
        #expect(text.contains("button_opacity: number, default 0.45"))
        #expect(text.contains("button_style: string (floating | minimal), default \"floating\""))
        #expect(text.contains("menu: string, default \"default\""))
        #expect(text.contains("{ builtin = \"name\" }"))
        #expect(text.contains("\"open_menu\"  Open terminal menu: opens the terminal's menu"))
        #expect(text.contains(#"The built-in default menu is: items = ["sessions", "session_list", "hosts", "divider","#))
    }

    @Test func instructionsHaveAWorkedMenuExampleThatLoads() throws {
        let text = ConfigAgentInstructions.text(remotePath: "~/c.toml")
        #expect(text.contains("6. Add a menu entry that types a command"))
        #expect(text.contains(ConfigAgentInstructions.menuEntryExample))
        #expect(text.contains("\"open_menu\""))

        var base = Presets.defaultConfiguration
        base.menus = []
        let loaded = try ConfigCodec.decode(ConfigCodec.encode(base) + "\n" + ConfigAgentInstructions.menuExample + "\n")
        #expect(loaded.warnings.isEmpty)
        let menu = try #require(loaded.configuration.menu(id: "default"))
        let entry = MenuItem.action("git status", .text("git status", enter: true), symbol: "terminal")
        #expect(menu.items.contains(entry))
        // The rest of the example is the built-in default menu.
        #expect(menu.items.filter { $0 != entry } == Presets.defaultMenu.items)
    }
}
