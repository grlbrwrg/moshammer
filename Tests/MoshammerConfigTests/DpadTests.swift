import Testing
@testable import MoshammerConfig

/// The arrow pad action (`action = "dpad"`): a key bar button that opens the four arrow keys.
@Suite struct DpadTests {
    static let bar = """
    [[keybars]]
    id = "pad"
    name = "Pad"

    [[keybars.pages]]
    buttons = [
      { label = "Arrows", symbol = "dpad", action = "dpad" },
      { label = "Esc", action = { key = "esc" } },
    ]
    """

    private func errors(_ configuration: Configuration) -> [ConfigIssue] {
        configuration.validate().filter { $0.severity == .error }
    }

    @Test func roundTripsAsAPlainString() throws {
        let text = defaultTOML(appending: Self.bar)
        let loaded = try ConfigCodec.decode(text)
        #expect(loaded.warnings.isEmpty)
        let button = try #require(loaded.configuration.keyBar(id: "pad")?.pages[0].buttons[0])
        #expect(button == KeyBarButton("Arrows", .dpad, symbol: "dpad"))

        let saved = ConfigCodec.encode(loaded.configuration)
        #expect(saved.contains(#"{ action = "dpad", label = "Arrows", symbol = "dpad" }"#))
        #expect(try ConfigCodec.decode(saved).configuration == loaded.configuration)
        // Additive: the schema version did not move.
        #expect(Configuration.schemaVersion == 1)
    }

    @Test func alwaysMeansTheFourArrows() {
        #expect(Action.dpadKeys == ["up", "left", "down", "right"])
        #expect(Action.dpadKeys.allSatisfy { KeyChord($0).isValidKey })
        #expect(Action.dpad.flattened == [.dpad])
        #expect(Action.dpad.summary == "Arrow pad (↑ ← ↓ →)")
    }

    @Test func presetHasOnePadInsteadOfFourArrows() {
        let main = Presets.claudeZellijKeyBar.pages[0].buttons
        #expect(main.map(\.label) == [
            "Esc", "Tab", "Ctrl", "Alt", ":", "/", "Arrows", "/clear⏎", "◀ Tab", "Tab ▶", "Paste", "Mic",
        ])
        #expect(main[6] == KeyBarButton("Arrows", .dpad, symbol: "dpad"))
        let arrows: [Action] = [.key("left"), .key("up"), .key("down"), .key("right")]
        #expect(!Presets.claudeZellijKeyBar.allActions.contains { arrows.contains($0) })
        #expect(errors(Presets.defaultConfiguration).isEmpty)
    }

    @Test func allowedOnKeyBarButtonsOnly() {
        // A key bar button: fine (the preset has one).
        #expect(errors(Presets.defaultConfiguration).isEmpty)

        var gesture = Presets.defaultConfiguration
        gesture.gestureMaps[0][.longPress] = .dpad
        #expect(errors(gesture) == [ConfigIssue(.error, path: "gesture_maps[0].long_press", Configuration.dpadPlacement)])

        // Not as a step of a sequence, even on a key bar button.
        var step = Presets.defaultConfiguration
        step.keyBars[0].pages[0].buttons[0].action = .sequence([.key("a"), .dpad], delayMs: 10)
        #expect(errors(step) == [
            ConfigIssue(.error, path: "keybars[0].pages[0].buttons[0].action.sequence[1]", Configuration.dpadPlacement),
        ])

        var zellij = Presets.defaultConfiguration
        zellij.zellijActions["new_tab"] = .dpad
        zellij.zellijActions["scroll_mode"] = .sequence([.key("s", ctrl: true), .dpad])
        #expect(errors(zellij) == [
            ConfigIssue(.error, path: "zellij_actions.new_tab", Configuration.dpadPlacement),
            ConfigIssue(.error, path: "zellij_actions.scroll_mode[1]", Configuration.dpadPlacement),
        ])

        var scroll = Presets.defaultConfiguration
        scroll.profiles = [Profile(id: "a", name: "A", host: "h", user: "u")]
        scroll.profiles[0].scroll = ScrollSettings(mode: .keys, up: .dpad, down: .key("down"))
        #expect(errors(scroll) == [ConfigIssue(.error, path: "profiles[0].scroll.up", Configuration.dpadPlacement)])
        #expect(Configuration.dpadPlacement.contains("only works as the action of a key bar button"))
    }

    @Test func aFileWithThePadInAGestureDoesNotLoad() {
        let text = defaultTOML().replacingOccurrences(
            of: "swipe_left = { zellij = \"tab_next\" }", with: "swipe_left = \"dpad\"")
        #expect(issues(text) == [ConfigIssue(.error, path: "gesture_maps[0].swipe_left", Configuration.dpadPlacement)])
    }

    @Test func editorOffersThePadForKeyBarButtonsOnly() {
        #expect(ActionDraft.Kind.dpad.title == "Arrow pad (d-pad)")
        #expect(ActionDraft.Kind.keyBarButton.contains(.dpad))
        #expect(Set(ActionDraft.Kind.keyBarButton) == Set(ActionDraft.Kind.allCases))
        #expect(!ActionDraft.Kind.general.contains(.dpad))
        #expect(ActionDraft.Kind.general.count == ActionDraft.Kind.allCases.count - 1)
        #expect(!ActionDraft.Kind.inputOnly.contains(.dpad))
        #expect(!ActionDraft.Kind.steps(of: ActionDraft.Kind.keyBarButton).contains(.dpad))
        #expect(ActionDraft.Kind.steps(of: ActionDraft.Kind.inputOnly) == ActionDraft.Kind.inputOnly)
    }

    @Test func editorDraftRoundTrips() {
        #expect(ActionDraft(.dpad).kind == .dpad)
        #expect(ActionDraft(.dpad).action == .dpad)
        #expect(ActionDraft(kind: .dpad).action == .dpad)

        // Changing an arrow button into the pad in the editor, and saving it.
        var config = Presets.defaultConfiguration
        var draft = ActionDraft(.key("up"))
        draft.kind = .dpad
        config.keyBars[0].pages[1].buttons.append(KeyBarButton("Arrows", draft.action, symbol: "dpad"))
        #expect(errors(config).isEmpty)
        #expect((try? ConfigCodec.decode(ConfigCodec.encode(config)).configuration) == config)
    }
}
