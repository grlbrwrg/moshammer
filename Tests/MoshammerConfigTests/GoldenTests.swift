import Foundation
import Testing
@testable import MoshammerConfig

@Suite struct GoldenTests {
    @Test func defaultConfigMatchesGoldenFile() throws {
        let actual = ConfigCodec.encode(Presets.defaultConfiguration)
        if Fixture.updating {
            try Fixture.write("default-config.toml", actual)
            return
        }
        let expected = try Fixture.read("default-config.toml")
        #expect(actual == expected, """
            Default config TOML changed. If intended, rerun with MOSHAMMER_UPDATE_GOLDEN=1.
            Diff (- golden, + actual):
            \(lineDiff(expected: expected, actual: actual))
            """)
    }

    @Test func goldenFileLoadsAsDefaultConfig() throws {
        let loaded = try load(try Fixture.read("default-config.toml"))
        #expect(loaded.configuration == Presets.defaultConfiguration)
        #expect(loaded.warnings.isEmpty)
        #expect(loaded.migratedFrom.isEmpty)
        #expect(!loaded.hasComments)
    }

    @Test func defaultConfigIsValid() {
        #expect(Presets.defaultConfiguration.validate().isEmpty)
    }

    @Test func roundTripIsStable() throws {
        for text in [defaultTOML(), defaultTOML(appending: sampleProfileTOML), try Fixture.read("full-example.toml")] {
            let first = try load(text).configuration
            let saved = ConfigCodec.encode(first)
            let second = try load(saved).configuration
            #expect(second == first)
            #expect(ConfigCodec.encode(second) == saved)
        }
    }

    @Test func fullExampleFromDocsLoadsWithoutWarnings() throws {
        // docs/config.md embeds this file; keep them in sync.
        let loaded = try load(try Fixture.read("full-example.toml"))
        #expect(loaded.warnings.isEmpty, "\(loaded.warnings)")
        #expect(loaded.hasComments)
        let c = loaded.configuration
        #expect(c.profiles.map(\.id) == ["devbox", "pi"])
        #expect(c.app.defaultProfile == "devbox")
    }

    @Test func docsExampleMatchesFixture() throws {
        let docs = Fixture.directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/config.md")
        let text = String(decoding: try Data(contentsOf: docs), as: UTF8.self)
        let section = try #require(text.range(of: "## Full example"))
        let start = try #require(text.range(of: "```toml\n", range: section.upperBound..<text.endIndex))
        let end = try #require(text.range(of: "```\n", range: start.upperBound..<text.endIndex))
        let example = String(text[start.upperBound..<end.lowerBound])
        let fixture = try Fixture.read("full-example.toml")
        #expect(example == fixture, "docs/config.md example differs from fixture:\n\(lineDiff(expected: fixture, actual: example))")
    }

    @Test func presetsResolveZellijActionsToKeys() {
        let c = Presets.defaultConfiguration
        let next = c.resolve(c.gestureMap(id: "default")![.swipeLeft]!)
        #expect(next == .sequence([.key("t", ctrl: true), .key("l"), .key("t", ctrl: true)]))
        for bar in c.keyBars {
            for a in bar.allActions.flatMap(\.flattened).map(c.resolve) {
                if case .zellij = a.kind { Issue.record("unresolved \(a)") }
            }
        }
    }

    @Test func scrollPresetsAreValid() throws {
        for preset in Presets.scrollPresets {
            var c = Presets.defaultConfiguration
            c.profiles = [Profile(id: "p", name: "P", host: "h", user: "u", scroll: preset.settings)]
            #expect(c.validate().filter { $0.severity == .error }.isEmpty, "\(preset.id)")
        }
    }
}
