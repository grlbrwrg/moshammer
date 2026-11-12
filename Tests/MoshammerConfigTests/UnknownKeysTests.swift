import Testing
@testable import MoshammerConfig

@Suite struct UnknownKeysTests {
    static let text = #"""
    schema_version = 1
    future_top = "keep me"

    [app]
    lock_timeout_seconds = 30
    future_app = 7

    [future_table]
    a = 1
    nested = { b = [1, 2, 3], c = { d = "deep" } }

    [[future_table.items]]
    name = "x"

    [zellij_actions]
    tab_next = { key = "l", alt = true, future_action_flag = true }

    [[profiles]]
    id = "devbox"
    host = "dev.example.com"
    user = "alice"
    future_profile = "p"

    [profiles.scroll]
    mode = "keys"
    future_scroll = 1.5
    up = { key = "up", future_in_action = "a" }
    down = { sequence = [{ key = "down", future_in_step = 1 }], delay_ms = 5, future_seq = true }

    [profiles.mosh]
    future_mosh = ["x"]

    [profiles.voice]
    future_voice = false

    [profiles.future_profile_table]
    z = 1

    [[profiles]]
    id = "second"
    host = "h"
    user = "u"

    [[keybars]]
    id = "claude-zellij"
    future_keybar = 1

    [[keybars.pages]]
    future_page = "pg"
    buttons = [
      { label = "N", action = { zellij = "tab_next" }, future_button = "b" },
    ]

    [[gesture_maps]]
    id = "default"
    future_gesture = { key = "x" }
    tap = { key = "esc", future_tap = 2 }

    [[themes]]
    id = "dracula"
    foreground = "#ffffff"
    background = "#000000"
    palette = ["#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000",
               "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000"]
    future_theme = { bold_is_bright = true }
    """#

    @Test func unknownKeysAreWarnedAboutAndKept() throws {
        let loaded = try load(Self.text)
        let warned = Set(loaded.warnings.map(\.path))
        for path in [
            "future_top", "future_table", "app.future_app", "zellij_actions.tab_next.future_action_flag",
            "profiles[0].future_profile", "profiles[0].future_profile_table", "profiles[0].scroll.future_scroll",
            "profiles[0].scroll.up.future_in_action", "profiles[0].scroll.down.sequence[0].future_in_step",
            "profiles[0].scroll.down.future_seq", "profiles[0].mosh.future_mosh", "profiles[0].voice.future_voice",
            "keybars[0].future_keybar", "keybars[0].pages[0].future_page", "keybars[0].pages[0].buttons[0].future_button",
            "gesture_maps[0].future_gesture", "gesture_maps[0].tap.future_tap", "themes[0].future_theme",
        ] {
            #expect(warned.contains(path), "missing warning for \(path)")
        }
        #expect(loaded.warnings.allSatisfy { $0.severity == .warning })
    }

    @Test func unknownKeysSurviveModifyAndSave() throws {
        var c = try load(Self.text).configuration
        // Modify at several levels, reorder, add.
        c.profiles[0].port = 2200
        c.profiles[0].scroll.pixelsPerStep = 40
        c.profiles.reverse()
        c.keyBars[0].pages[0].buttons.append(KeyBarButton("P", .paste))
        c.themes[0].fontSize = 15
        c.themes.append(Presets.solarizedDark)

        let saved = ConfigCodec.encode(c)
        let doc = try AnyTOML.parse(saved)

        #expect(doc["future_top"] == .string("keep me"))
        #expect(doc["app"]?["future_app"] == .integer(7))
        #expect(doc["app"]?["lock_timeout_seconds"] == .integer(30))
        #expect(doc["future_table"]?["nested"]?["c"]?["d"] == .string("deep"))
        #expect(doc["future_table"]?["items"]?.arrayValue?.first?["name"] == .string("x"))
        #expect(doc["zellij_actions"]?["tab_next"]?["future_action_flag"] == .boolean(true))

        let devbox = doc["profiles"]?.arrayValue?[1]
        #expect(devbox?["id"] == .string("devbox"))
        #expect(devbox?["port"] == .integer(2200))
        #expect(devbox?["future_profile"] == .string("p"))
        #expect(devbox?["future_profile_table"]?["z"] == .integer(1))
        #expect(devbox?["scroll"]?["future_scroll"] == .float(1.5))
        #expect(devbox?["scroll"]?["pixels_per_step"] == .float(40))
        #expect(devbox?["scroll"]?["up"]?["future_in_action"] == .string("a"))
        #expect(devbox?["scroll"]?["down"]?["future_seq"] == .boolean(true))
        #expect(devbox?["scroll"]?["down"]?["sequence"]?.arrayValue?.first?["future_in_step"] == .integer(1))
        #expect(devbox?["mosh"]?["future_mosh"] == .array([.string("x")]))
        #expect(devbox?["voice"]?["future_voice"] == .boolean(false))
        #expect(doc["profiles"]?.arrayValue?[0]["future_profile"] == nil)

        let bar = doc["keybars"]?.arrayValue?.first
        #expect(bar?["future_keybar"] == .integer(1))
        let page = bar?["pages"]?.arrayValue?.first
        #expect(page?["future_page"] == .string("pg"))
        #expect(page?["buttons"]?.arrayValue?.first?["future_button"] == .string("b"))
        #expect(page?["buttons"]?.arrayValue?.count == 2)

        let map = doc["gesture_maps"]?.arrayValue?.first
        #expect(map?["future_gesture"] == .table(["key": .string("x")]))
        #expect(map?["tap"]?["future_tap"] == .integer(2))

        let theme = doc["themes"]?.arrayValue?.first
        #expect(theme?["future_theme"]?["bold_is_bright"] == .boolean(true))
        #expect(theme?["font_size"] == .float(15))

        // And the saved text loads back to the same model.
        #expect(try load(saved).configuration == c)
    }

    @Test func changingActionKindDropsOldKindKeysButKeepsUnknownOnes() throws {
        var c = try load(Self.text).configuration
        var up = c.profiles[0].scroll.up!
        up.kind = .text("k", enter: false)
        c.profiles[0].scroll.up = up
        let doc = try AnyTOML.parse(ConfigCodec.encode(c))
        let saved = doc["profiles"]?.arrayValue?[0]["scroll"]?["up"]
        #expect(saved == .table(["text": .string("k"), "future_in_action": .string("a")]))
    }
}
