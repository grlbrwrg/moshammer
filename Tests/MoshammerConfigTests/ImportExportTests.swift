import Foundation
import Testing
@testable import MoshammerConfig

@Suite struct ImportExportTests {
    @Test func keyBarSnippetIsStandaloneAndIncludesUsedZellijActions() throws {
        let snippet = try #require(Presets.defaultConfiguration.exportKeyBar(id: "claude-zellij"))
        #expect(snippet.hasPrefix("schema_version = 1\n"))
        #expect(!snippet.contains("[app]"))
        #expect(!snippet.contains("[[themes]]"))
        let doc = try AnyTOML.parse(snippet)
        #expect(doc["zellij_actions"]?.tableValue?.keys.sorted() ==
            ["new_tab", "scroll_mode", "scroll_page_down", "scroll_page_up", "tab_next", "tab_prev"])
        #expect(doc["keybars"]?.arrayValue?.count == 1)

        // Importing into an empty config brings everything the key bar needs.
        let result = try Configuration().importing(snippet)
        #expect(result.configuration.keyBars == [Presets.claudeZellijKeyBar])
        #expect(result.configuration.zellijActions == Presets.zellijActions)
        #expect(result.changes.allSatisfy { $0.outcome == .added })
    }

    @Test func themeSnippetRoundTrip() throws {
        let snippet = try #require(Presets.defaultConfiguration.exportTheme(id: "solarized-dark"))
        #expect(Presets.defaultConfiguration.exportTheme(id: "nope") == nil)
        let result = try Configuration().importing(snippet)
        #expect(result.configuration.themes == [Presets.solarizedDark])
        // Snippets may omit schema_version.
        let bare = snippet.replacingOccurrences(of: "schema_version = 1\n", with: "")
        #expect(try Configuration().importing(bare).configuration.themes == [Presets.solarizedDark])
    }

    @Test func identicalItemsAreNotDuplicated() throws {
        let base = Presets.defaultConfiguration
        let result = try base.importing(base.exportTOML())
        #expect(result.configuration == base)
        #expect(result.changes.allSatisfy { $0.outcome == .identical })
    }

    static func changedBar() -> String {
        var c = Presets.defaultConfiguration
        c.keyBars[0].name = "Mine"
        c.zellijActions["tab_next"] = .key("l", alt: true)
        return c.exportKeyBar(id: "claude-zellij")!
    }

    @Test func renameOnCollisionRewritesReferences() throws {
        let result = try Presets.defaultConfiguration.importing(Self.changedBar(), policy: .rename)
        let c = result.configuration
        #expect(c.keyBars.map(\.id) == ["claude-zellij", "claude-zellij-2"])
        #expect(c.keyBars[0] == Presets.claudeZellijKeyBar)
        #expect(c.zellijActions["tab_next"] == Presets.zellijActions["tab_next"])
        #expect(c.zellijActions["tab_next-2"] == .key("l", alt: true))
        let imported = c.keyBar(id: "claude-zellij-2")!
        #expect(imported.name == "Mine")
        #expect(imported.pages[0].buttons.contains { $0.action == .zellij("tab_next-2") })
        #expect(imported.pages[0].buttons.contains { $0.action == .zellij("tab_prev") })
        #expect(result.changes.contains(ImportChange(kind: .keyBar, id: "claude-zellij", outcome: .renamed(to: "claude-zellij-2"))))
        #expect(result.changes.contains(ImportChange(kind: .zellijAction, id: "tab_next", outcome: .renamed(to: "tab_next-2"))))
        #expect(result.changes.contains(ImportChange(kind: .zellijAction, id: "tab_prev", outcome: .identical)))
    }

    @Test func replaceAndSkipPolicies() throws {
        let replaced = try Presets.defaultConfiguration.importing(Self.changedBar(), policy: .replace).configuration
        #expect(replaced.keyBars.map(\.name) == ["Mine"])
        #expect(replaced.zellijActions["tab_next"] == .key("l", alt: true))

        let skipped = try Presets.defaultConfiguration.importing(Self.changedBar(), policy: .skip).configuration
        #expect(skipped == Presets.defaultConfiguration)
    }

    @Test func importedProfilesFollowRenamedItems() throws {
        var other = Presets.defaultConfiguration
        other.themes[0].fontSize = 18  // differs from the target's "dracula"
        other.profiles = [Profile(id: "devbox", name: "Dev", host: "h", user: "u", theme: "dracula")]
        let result = try Presets.defaultConfiguration.importing(other.exportTOML())
        let c = result.configuration
        #expect(c.profile(id: "devbox")?.theme == "dracula-2")
        #expect(c.theme(id: "dracula-2")?.fontSize == 18)
    }

    @Test func importThatWouldBreakTheConfigIsRejected() {
        let snippet = """
        [[profiles]]
        id = "x"
        host = "h"
        user = "u"
        theme = "not-here"
        """
        #expect(throws: ConfigError.self) { try Presets.defaultConfiguration.importing(snippet) }
        do {
            _ = try Presets.defaultConfiguration.importing(snippet)
        } catch {
            #expect(errorPaths(error.issues) == ["profiles[0].theme"])
        }
    }

    @Test func gestureMapSnippet() throws {
        let snippet = try #require(Presets.defaultConfiguration.exportGestureMap(id: "default"))
        let doc = try AnyTOML.parse(snippet)
        #expect(doc["zellij_actions"]?.tableValue?.keys.sorted() == ["tab_next", "tab_prev"])
        #expect(try Configuration().importing(snippet).configuration.gestureMaps == [Presets.defaultGestureMap])
    }
}
