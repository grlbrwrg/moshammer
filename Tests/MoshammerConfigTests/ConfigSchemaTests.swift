import Foundation
import Testing
@testable import MoshammerConfig

/// The schema reference (part of the agent instructions) names every key the model reads and writes.
struct ConfigSchemaTests {
    /// A configuration with every optional key set.
    private func everything() throws -> Configuration {
        var c = try ConfigCodec.decode(try Fixture.read("full-example.toml")).configuration
        c.app.keybarHaptics = false
        c.app.walkingMode = true
        c.app.walkingReadBack = true
        c.app.walkingSpeechRate = 1.25
        c.app.walkingTalkOver = .always
        c.app.walkingVoices = ["work/backend": "com.apple.voice.enhanced.en-US.Ava"]
        c.app.outputFPS = 60
        c.app.lockEnabled = false
        c.themes[0].selection = "#112233"
        c.profiles[0].scroll.up = .key("up")
        c.profiles[0].scroll.down = .key("down")
        c.profiles[0].voice.activation = .pushToTalk
        c.profiles[0].moshPrediction = .never
        c.keyBars[0].pages[0].buttons.append(KeyBarButton("x", .sequence([.key("a", ctrl: true, alt: true, shift: true)], delayMs: 5), symbol: "mic"))
        c.keyBars[0].pages[0].buttons.append(KeyBarButton("m", .modifier(.alt)))
        for gesture in Gesture.allCases where c.gestureMaps[0][gesture] == nil { c.gestureMaps[0][gesture] = .key("esc") }
        c.newHosts = NewHostDefaults(startupCommand: "", keyBar: "k", gestures: "g", theme: "t", menu: "m",
                                     scroll: ScrollSettings(mode: .keys, up: .key("up"), down: .key("down")))
        return c
    }

    private func table(_ path: [String]) -> ConfigSchema.Table? { ConfigSchema.tables.first { $0.path == path } }

    private func check(_ value: TOMLTable, path: [String], missing: inout [String]) {
        guard let schema = table(path) else {
            missing.append("no table for " + path.joined(separator: "."))
            return
        }
        for (key, child) in value {
            if schema.hasFreeKeys {
                checkAction(child, at: path + [key], missing: &missing)
                continue
            }
            guard let field = schema.fields.first(where: { $0.name == key }) else {
                missing.append((path + [key]).joined(separator: "."))
                continue
            }
            if field.type == "action" {
                checkAction(child, at: path + [key], missing: &missing)
            } else if let t = child.tableValue {
                check(t, path: path + [key], missing: &missing)
            } else if let items = child.arrayValue {
                for item in items {
                    if let t = item.tableValue { check(t, path: path + [key], missing: &missing) }
                }
            }
        }
    }

    private func checkAction(_ value: AnyTOML, at path: [String], missing: inout [String]) {
        if let items = value.arrayValue { items.forEach { checkAction($0, at: path, missing: &missing) } }
        guard let t = value.tableValue else { return }
        for (key, child) in t {
            if !ConfigSchema.actionKeys.contains(key) { missing.append("action key \(key) at " + path.joined(separator: ".")) }
            if key == "sequence" { checkAction(child, at: path, missing: &missing) }
        }
    }

    @Test func everyKeyTheModelWritesIsInTheSchema() throws {
        var missing: [String] = []
        check(try everything().toTOML(), path: [], missing: &missing)
        #expect(missing == [])
    }

    @Test func everySchemaKeyIsKnownToTheDecoder() throws {
        // A key the decoder does not know gets an "is not a known setting" warning. Build a
        // document that has every schema key of the flat tables and expect no such warning
        // for them.
        let full = try everything().toTOML()
        let written = Set(flatten(full, path: []))
        for table in ConfigSchema.tables where !table.hasFreeKeys {
            for field in table.fields {
                let name = (table.path + [field.name]).joined(separator: ".")
                #expect(written.contains(name), "schema key \(name) is never written by the model")
            }
        }
    }

    private func flatten(_ table: TOMLTable, path: [String]) -> [String] {
        table.flatMap { key, value -> [String] in
            var out = [(path + [key]).joined(separator: ".")]
            if let t = value.tableValue { out += flatten(t, path: path + [key]) }
            for item in value.arrayValue ?? [] {
                if let t = item.tableValue { out += flatten(t, path: path + [key]) }
            }
            return out
        }
    }

    @Test func referenceListsEnumsDefaultsAndActions() {
        let text = ConfigSchema.reference
        #expect(text.contains("transport: string (ssh | mosh), default \"ssh\""))
        #expect(text.contains("clipboard_osc52: string (allow | ask | deny), default \"ask\""))
        #expect(text.contains("lock_timeout_seconds: integer, default 60"))
        #expect(text.contains("mode: string (review | auto_send | auto_send_enter), default \"auto_send\""))
        #expect(text.contains("\"dpad\""))
        #expect(text.contains("{ text = \"git status\", enter = true }"))
        #expect(text.contains("page_up"))
        for gesture in Gesture.allCases { #expect(text.contains("  \(gesture.rawValue): action")) }
        #expect(text.contains("schema version \(Configuration.schemaVersion)"))
    }
}

/// The copied agent instructions are self-contained and cannot go stale.
struct ConfigAgentInstructionsTests {
    private let text = ConfigAgentInstructions.text(remotePath: "~/cfg/my moshammer.toml")

    @Test func mentionTheConfiguredPathAndTheReviewWorkflow() {
        #expect(text.contains("~/cfg/my moshammer.toml"))
        #expect(!text.contains(ConfigAgentInstructions.pathPlaceholder))
        #expect(text.contains("Settings › Config sync"))
        #expect(text.contains("Check now"))
        #expect(text.contains("the phone is the validator"))
        #expect(text.contains("Nothing is\n     applied until they tap Apply") || text.contains("until they tap Apply"))
        #expect(text.contains("Copy issues"))
        #expect(text.contains("`path: message`"))
        // No tool to install or run on the host.
        #expect(!text.contains("moshammer-config"))
        #expect(!text.lowercased().contains("install"))
    }

    @Test func containEveryKeyOfTheModelAndTheWholeReference() throws {
        #expect(text.contains(ConfigSchema.reference))
        // Every TOML key the model writes (ConfigSchemaTests checks the schema against the
        // model; here, the copied text against both).
        var c = try ConfigCodec.decode(try Fixture.read("full-example.toml")).configuration
        c.app.keybarHaptics = false
        c.app.walkingMode = true
        c.app.walkingReadBack = true
        c.app.walkingSpeechRate = 1.25
        c.themes[0].selection = "#112233"
        c.profiles[0].scroll.up = .key("up")
        c.profiles[0].scroll.down = .key("down")
        func keys(_ value: AnyTOML) -> Set<String> {
            var out = Set<String>()
            if let t = value.tableValue {
                for (k, v) in t { out.insert(k); out.formUnion(keys(v)) }
            }
            for item in value.arrayValue ?? [] { out.formUnion(keys(item)) }
            return out
        }
        var doc = c.toTOML()
        doc["zellij_actions"] = nil   // its keys are user-chosen names
        let all = keys(.table(doc)).union(ConfigSchema.actionKeys)
        for key in all.sorted() { #expect(text.contains(key), "key \(key) is missing from the agent instructions") }
        for table in ConfigSchema.tables {
            for field in table.fields { #expect(text.contains("  \(field.name): \(field.type)")) }
        }
        for name in KeyChord.namedKeys { #expect(text.contains(name)) }
        for (name, _) in Action.unitNames { #expect(text.contains("\"\(name)\"")) }
        #expect(text.contains("schema_version"))
        #expect(text.contains("Comments are allowed, but they are lost"))
        #expect(text.contains("No secrets in this file"))
    }

    @Test func examplesAreValid() throws {
        let withHost = ConfigCodec.encode(Presets.defaultConfiguration) + "\n" + ConfigAgentInstructions.hostExample + "\n"
        let loaded = try ConfigCodec.decode(withHost)
        #expect(loaded.configuration.profiles.map(\.id) == ["buildbox"])
        #expect(loaded.warnings.isEmpty)

        let bar = "schema_version = 1\n[[keybars]]\nid = \"b\"\n[[keybars.pages]]\nbuttons = [\n\(ConfigAgentInstructions.buttonExample)\n]\n"
        let button = try ConfigCodec.decode(bar).configuration.keyBars[0].pages[0].buttons[0]
        #expect(button == KeyBarButton("gs", .text("git status", enter: true)))

        var voice = withHost + "[profiles.voice]\nlanguage = \"de\"\nmode = \"auto_send_enter\"\nactivation = \"push_to_talk\"\n"
        #expect(try ConfigCodec.decode(voice).configuration.profiles[0].voice
            == VoiceSettings(language: .de, mode: .autoSendEnter, activation: .pushToTalk))
        voice = "schema_version = 1\n[[gesture_maps]]\nid = \"g\"\ndouble_tap = { key = \"esc\" }\ntwo_finger_tap = \"open_session_picker\"\nlong_press = \"paste\"\n"
        #expect(try ConfigCodec.decode(voice).configuration.gestureMaps[0][.doubleTap] == .key("esc"))
    }

    /// docs/config-agent-guide.md is generated; `MOSHAMMER_UPDATE_GOLDEN=1` rewrites it.
    @Test func guideFileMatchesTheSource() throws {
        let url = Fixture.directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/config-agent-guide.md")
        if Fixture.updating {
            try Data(ConfigAgentInstructions.guide.utf8).write(to: url)
            return
        }
        let onDisk = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(onDisk == ConfigAgentInstructions.guide, "docs/config-agent-guide.md is stale; run MOSHAMMER_UPDATE_GOLDEN=1 swift test --filter MoshammerConfigTests")
    }
}
