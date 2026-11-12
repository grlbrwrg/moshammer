import Testing
@testable import MoshammerConfig

@Suite struct ParsingTests {
    @Test func syntaxErrorsHaveLineAndColumn() {
        let cases: [(String, Int, Int)] = [
            ("schema_version = 1\n\n[[profiles]]\nid = \"a\"\nport = 22\nport = 23\n", 6, 8),
            ("schema_version = 1\n[app]\nlink_open_mode = \"in_app\n", 3, 25),
            ("schema_version = 1\n[[[x]]\n", 2, 3),
        ]
        for (text, line, column) in cases {
            do {
                _ = try ConfigCodec.decode(text)
                Issue.record("expected a syntax error for \(text)")
            } catch {
                guard case .syntax(let l, let c, let message) = error else {
                    Issue.record("expected .syntax, got \(error)")
                    continue
                }
                #expect(l == line, "\(message)")
                #expect(c >= 1)
                if column > 0 { #expect(c == column, "\(message)") }
                #expect(error.description.hasPrefix("The config file is not valid TOML (line \(line), column \(c)): "))
            }
        }
    }

    @Test func datetimesAreReportedNotCrashing() {
        #expect(throws: ConfigError.self) { try ConfigCodec.decode("schema_version = 1\nwhen = 1979-05-27T07:32:00Z\n") }
        do {
            _ = try ConfigCodec.decode("schema_version = 1\nwhen = 1979-05-27\n")
        } catch {
            guard case .unsupportedTOML = error else { Issue.record("got \(error)"); return }
        }
    }

    @Test func escapesSurviveRoundTrip() throws {
        let text = defaultTOML(appending: #"""
        [[keybars]]
        id = "esc"

        [[keybars.pages]]
        buttons = [
          { label = "esc-up", action = { text = "\u001b[A" } },
          { label = "clear", action = { text = "/clear\n" } },
          { label = "quotes", action = { text = "say \"hi\"\t\\ ok" } },
          { label = "Grüße 🖥️", action = { text = "ümlaut ⏎ \u007f" } },
          { label = 'literal \n', action = { text = 'C:\path' } },
        ]
        """#)
        let c = try load(text).configuration
        let buttons = c.keyBar(id: "esc")!.pages[0].buttons
        #expect(buttons[0].action == .text("\u{1b}[A"))
        #expect(buttons[1].action == .text("/clear\n"))
        #expect(buttons[2].action == .text("say \"hi\"\t\\ ok"))
        #expect(buttons[3].label == "Grüße 🖥️")
        #expect(buttons[3].action == .text("ümlaut ⏎ \u{7f}"))
        #expect(buttons[4].label == "literal \\n")
        #expect(buttons[4].action == .text("C:\\path"))

        let saved = ConfigCodec.encode(c)
        #expect(saved.contains(#"{ action = { text = "\u001b[A" }, label = "esc-up" }"#))
        #expect(saved.contains(#"{ action = { text = "/clear\n" }, label = "clear" }"#))
        #expect(saved.contains(#"text = "say \"hi\"\t\\ ok""#))
        #expect(saved.contains(#"text = "ümlaut ⏎ \u007f""#))
        #expect(try load(saved).configuration == c)
    }

    @Test func commentDetection() {
        #expect(ConfigCodec.containsComments("a = 1 # note\n"))
        #expect(ConfigCodec.containsComments("# top\na = 1\n"))
        #expect(!ConfigCodec.containsComments("a = \"#ffffff\"\nb = 'x#y'\n"))
        #expect(!ConfigCodec.containsComments("a = \"say \\\"#\\\"\"\n"))
        #expect(!ConfigCodec.containsComments("a = \"\"\"\nline # not a comment\n\"\"\"\n"))
        #expect(ConfigCodec.containsComments("a = '''\n#x\n''' # yes\n"))
    }

    @Test func actionShorthands() throws {
        let c = try load(defaultTOML(appending: """
        [[gesture_maps]]
        id = "g"
        tap = [{ key = "a" }, { text = "b" }]
        double_tap = { sequence = [{ key = "a" }], delay_ms = 20 }
        long_press = "voice"
        two_finger_tap = { switch_session = 3 }
        """)).configuration
        let g = c.gestureMap(id: "g")!
        #expect(g[.tap] == .sequence([.key("a"), .text("b")]))
        #expect(g[.doubleTap] == .sequence([.key("a")], delayMs: 20))
        #expect(g[.longPress] == .voice)
        #expect(g[.twoFingerTap] == .switchSession(.index(3)))
        #expect(g[.swipeLeft] == nil)

        let saved = ConfigCodec.encode(c)
        #expect(saved.contains(#"tap = [{ key = "a" }, { text = "b" }]"#))
        #expect(saved.contains(#"double_tap = { delay_ms = 20, sequence = [{ key = "a" }] }"#))
        #expect(saved.contains(#"long_press = "voice""#))
    }

    @Test func emitterQuotesKeysAndFormatsFloats() {
        let e = TOMLEmitter()
        let out = e.emit(["a b": .integer(1), "x": .float(13), "y": .float(0.25), "t": .table(["k.z": .boolean(true)])])
        #expect(out == """
            "a b" = 1
            x = 13.0
            y = 0.25

            [t]
            "k.z" = true

            """)
    }
}
