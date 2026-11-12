import Testing
@testable import MoshammerConfig

@Suite struct KeyBarSymbolTests {
    private let bar = """
    [[keybars]]
    id = "sym"

    [[keybars.pages]]
    buttons = [
      { label = "Up", symbol = "arrow.up", action = { key = "up" } },
      { label = "Plain", action = { key = "a" } },
    ]
    """

    @Test func symbolIsOptionalAndRoundTrips() throws {
        let loaded = try load(defaultTOML(appending: bar))
        #expect(loaded.warnings.isEmpty, "\(loaded.warnings)")
        let buttons = try #require(loaded.configuration.keyBar(id: "sym")).pages[0].buttons
        #expect(buttons.map(\.symbol) == ["arrow.up", nil])
        #expect(buttons.map(\.label) == ["Up", "Plain"])

        let saved = ConfigCodec.encode(loaded.configuration)
        #expect(saved.contains(#"symbol = "arrow.up""#))
        #expect(try load(saved).configuration == loaded.configuration)
    }

    @Test func presetUsesSymbolsForArrowPadPasteAndMic() {
        let main = Presets.claudeZellijKeyBar.pages[0].buttons
        #expect(main.first { $0.action == .paste }?.symbol == "doc.on.clipboard")
        #expect(main.first { $0.action == .voice }?.symbol == "mic")
        #expect(main.first { $0.action == .dpad }?.symbol == "dpad")
        // Everything else is text.
        #expect(main.filter { $0.symbol != nil }.count == 3)
    }

    @Test func badSymbolNamesAreErrors() {
        let found = issues(defaultTOML(appending: """
        [[keybars]]
        id = "bad"

        [[keybars.pages]]
        buttons = [
          { label = "a", symbol = "", action = { key = "a" } },
          { label = "b", symbol = "arrow up", action = { key = "b" } },
          { label = "c", symbol = 3, action = { key = "c" } },
          { label = "d", symbol = "1.circle", action = { key = "d" } },
        ]
        """))
        let paths = errorPaths(found)
        let base = "keybars[1].pages[0].buttons"
        #expect(paths.contains("\(base)[0].symbol"))
        #expect(paths.contains("\(base)[1].symbol"))
        #expect(paths.contains("\(base)[2].symbol"))
        #expect(!paths.contains("\(base)[3].symbol"))
        #expect(found.first { $0.path == "\(base)[1].symbol" }?.message.contains("SF Symbol") == true)
    }
}
