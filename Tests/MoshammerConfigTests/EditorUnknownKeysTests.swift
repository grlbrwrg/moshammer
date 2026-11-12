import Testing
@testable import MoshammerConfig

/// The settings editors change the typed model and save through `ConfigStore`. Whatever they
/// do, keys the schema does not know must still be in the file afterwards (PLAN M9).
@Suite struct EditorUnknownKeysTests {
    @Test func unknownKeysSurviveEveryKindOfEditorSave() throws {
        let storage = InMemoryConfigStorage(["config.toml": UnknownKeysTests.text])
        let store = ConfigStore(storage: storage)
        var c = try store.load().config.configuration

        // App settings screen.
        c.app.linkOpenMode = .system
        c.app.defaultProfile = "second"
        c.app.keybarHaptics = false

        // Key bar editor: rename, edit a button through the action editor, add a button and a
        // page, move the button to the new page, reorder pages.
        c.keyBars[0].name = "Renamed"
        var draft = ActionDraft(c.keyBars[0].pages[0].buttons[0].action)
        #expect(draft.kind == .zellij)
        draft.zellijName = "tab_next"
        c.keyBars[0].pages[0].buttons[0].action = draft.action
        c.keyBars[0].pages[0].buttons[0].label = "Next"
        c.keyBars[0].pages[0].buttons[0].symbol = "arrow.right"
        var text = ActionDraft(kind: .text)
        text.text = "/clear"
        text.enter = true
        c.keyBars[0].addButton(KeyBarButton("/clear⏎", text.action), toPage: 0)
        c.keyBars[0].addPage()
        c.keyBars[0].moveButton(fromPage: 0, index: 1, toPage: 1)
        c.keyBars[0].moveButtons(inPage: 0, fromOffsets: [0], toOffset: 1)
        c.keyBars[0].movePages(fromOffsets: [1], toOffset: 0)
        // Key bar list: duplicate, new from preset.
        let copyIDResult = c.duplicate(.keyBar, id: "claude-zellij")
        let copyID = try #require(copyIDResult)
        c.addKeyBar(preset: Presets.plainShellKeyBar)

        // Zellij actions editor: edit one (keeping its unknown key), add one, rename one.
        var zellij = ActionDraft(try #require(c.zellijActions["tab_next"]))
        zellij.key = "n"
        c.zellijActions["tab_next"] = zellij.action
        c.zellijActions["new_one"] = ActionDraft(kind: .key).action
        do { let r = c.renameZellijAction("tab_next", to: "go_next"); #expect(r) }

        // Gesture map editor: change one gesture through the editor, clear and set others.
        var tap = ActionDraft(try #require(c.gestureMaps[0][.tap]))
        tap.ctrl = true
        c.gestureMaps[0][.tap] = tap.action
        c.gestureMaps[0][.longPress] = .paste
        c.gestureMaps[0][.swipeLeft] = nil
        c.duplicate(.gestureMap, id: "default")

        // Theme editor and list.
        c.themes[0].fontFamily = "JetBrains Mono"
        c.themes[0].fontSize = 14.5
        c.themes[0].palette[1] = RGBColor(red: 255, green: 0, blue: 0).hexString
        c.themes[0].cursor = "#00ff00"
        c.addTheme(preset: Presets.nord)
        c.duplicate(.theme, id: "dracula")

        // Profile editor: scroll fields and the appearance pickers.
        c.profiles[0].scroll.pixelsPerStep = 32
        c.profiles[0].scroll.acceleration = 1.5
        var up = ActionDraft(try #require(c.profiles[0].scroll.up))
        up.alt = true
        c.profiles[0].scroll.up = up.action
        c.profiles[0].theme = "nord"
        c.profiles[1].keyBar = copyID

        #expect(try store.save(c) == .written(backedUp: true))
        #expect(storage.snapshot["config.toml.bak"] == UnknownKeysTests.text)
        let saved = try #require(storage.snapshot["config.toml"])
        let doc = try AnyTOML.parse(saved)

        // Top level and [app].
        #expect(doc["future_top"] == .string("keep me"))
        #expect(doc["future_table"]?["nested"]?["c"]?["d"] == .string("deep"))
        #expect(doc["future_table"]?["items"]?.arrayValue?.first?["name"] == .string("x"))
        #expect(doc["app"]?["future_app"] == .integer(7))
        #expect(doc["app"]?["keybar_haptics"] == .boolean(false))
        #expect(doc["app"]?["link_open_mode"] == .string("system"))

        // Zellij action: renamed and edited, unknown key intact.
        #expect(doc["zellij_actions"]?["tab_next"] == nil)
        #expect(doc["zellij_actions"]?["go_next"] == .table(["key": .string("n"), "alt": .boolean(true), "future_action_flag": .boolean(true)]))

        // Profile, its sub-tables and the actions inside.
        let devbox = doc["profiles"]?.arrayValue?[0]
        #expect(devbox?["future_profile"] == .string("p"))
        #expect(devbox?["future_profile_table"]?["z"] == .integer(1))
        #expect(devbox?["scroll"]?["future_scroll"] == .float(1.5))
        #expect(devbox?["scroll"]?["pixels_per_step"] == .float(32))
        #expect(devbox?["scroll"]?["up"] == .table(["key": .string("up"), "alt": .boolean(true), "future_in_action": .string("a")]))
        #expect(devbox?["scroll"]?["down"]?["future_seq"] == .boolean(true))
        #expect(devbox?["scroll"]?["down"]?["sequence"]?.arrayValue?.first?["future_in_step"] == .integer(1))
        #expect(devbox?["mosh"]?["future_mosh"] == .array([.string("x")]))
        #expect(devbox?["voice"]?["future_voice"] == .boolean(false))

        // Key bar: bar, page and button level. The page with the unknown key is now second.
        let bar = doc["keybars"]?.arrayValue?.first
        #expect(bar?["name"] == .string("Renamed"))
        #expect(bar?["future_keybar"] == .integer(1))
        let pages = bar?["pages"]?.arrayValue
        #expect(pages?.count == 2)
        #expect(pages?[0]["buttons"]?.arrayValue?.first?["label"] == .string("/clear⏎"))
        #expect(pages?[1]["future_page"] == .string("pg"))
        let button = pages?[1]["buttons"]?.arrayValue?.first
        #expect(button?["future_button"] == .string("b"))
        #expect(button?["symbol"] == .string("arrow.right"))
        #expect(button?["action"] == .table(["zellij": .string("go_next")]))
        // The duplicate carries the unknown keys of its original (a faithful copy).
        #expect(doc["keybars"]?.arrayValue?[1]["future_keybar"] == .integer(1))

        // Gesture map.
        let map = doc["gesture_maps"]?.arrayValue?.first
        #expect(map?["future_gesture"] == .table(["key": .string("x")]))
        #expect(map?["tap"] == .table(["key": .string("esc"), "ctrl": .boolean(true), "future_tap": .integer(2)]))
        #expect(map?["long_press"] == .string("paste"))

        // Theme.
        let theme = doc["themes"]?.arrayValue?.first
        #expect(theme?["future_theme"]?["bold_is_bright"] == .boolean(true))
        #expect(theme?["font_family"] == .string("JetBrains Mono"))
        #expect(theme?["font_size"] == .float(14.5))
        #expect(theme?["palette"]?.arrayValue?[1] == .string("#ff0000"))

        // The file loads back to the same model, with the same unknown-key warnings as before
        // (none lost), apart from the ones that moved with their items.
        let reloaded = try store.load().config
        #expect(reloaded.configuration == c)
        let warned = Set(reloaded.warnings.map(\.path))
        for path in ["future_top", "future_table", "app.future_app", "zellij_actions.go_next.future_action_flag",
                     "profiles[0].future_profile", "profiles[0].scroll.up.future_in_action",
                     "keybars[0].future_keybar", "keybars[0].pages[1].future_page",
                     "keybars[0].pages[1].buttons[0].future_button", "gesture_maps[0].tap.future_tap",
                     "themes[0].future_theme"] {
            #expect(warned.contains(path), "missing warning for \(path)")
        }
    }

    @Test func importKeepsUnknownKeysOfTheCurrentConfig() throws {
        let c = try load(UnknownKeysTests.text).configuration
        let snippet = try #require(Configuration(themes: [Presets.nord]).exportTheme(id: "nord"))
        let merged = try c.previewImport(snippet).result.configuration
        let doc = try AnyTOML.parse(ConfigCodec.encode(merged))
        #expect(doc["future_top"] == .string("keep me"))
        #expect(doc["app"]?["future_app"] == .integer(7))
        #expect(doc["themes"]?.arrayValue?.first?["future_theme"]?["bold_is_bright"] == .boolean(true))
        #expect(doc["themes"]?.arrayValue?.count == 2)
    }
}
