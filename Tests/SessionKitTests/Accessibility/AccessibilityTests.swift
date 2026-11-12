import KeyStore
import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct KeyBarAccessibilityTests {
    private func label(_ action: TerminalAction, visible: String = "?") -> String {
        KeyBarAccessibility.describe(action, visibleLabel: visible).label
    }

    @Test func keysAreSpokenByName() {
        #expect(label(.key(KeyEvent(.escape)), visible: "⎋") == "Escape")
        #expect(label(.key(KeyEvent(.tab))) == "Tab")
        #expect(label(.key(KeyEvent(.arrowLeft)), visible: "←") == "Left arrow")
        #expect(label(.key(KeyEvent(.arrowUp))) == "Up arrow")
        #expect(label(.key(KeyEvent(.pageDown))) == "Page down")
        #expect(label(.key(KeyEvent(.function(5)))) == "F5")
        #expect(label(.key(KeyEvent(.character(":")))) == "Colon")
        #expect(label(.key(KeyEvent(.character("|")))) == "Pipe")
        #expect(label(.key(KeyEvent(.character(" ")))) == "Space")
        #expect(label(.key(KeyEvent(.character("x")))) == "x")
    }

    @Test func modifiersComeFirstInAFixedOrder() {
        #expect(label(.key(KeyEvent(.character("c"), modifiers: .control)), visible: "^C") == "Control c")
        #expect(label(.key(KeyEvent(.arrowUp, modifiers: [.shift, .alt, .control]))) == "Control Alt Shift Up arrow")
        #expect(label(.key(KeyEvent(.character("k"), modifiers: .super))) == "Command k")
    }

    @Test func stickyModifiersSayWhatTheyAreAndHowTheyWork() {
        let ctrl = KeyBarAccessibility.describe(.modifier(.ctrl), visibleLabel: "Ctrl")
        #expect(ctrl.label == "Control, sticky modifier")
        #expect(ctrl.hint?.contains("next key") == true)
        #expect(ctrl.hint?.contains("lock") == true)
        #expect(label(.modifier(.alt)) == "Alt, sticky modifier")
        #expect(KeyBarAccessibility.value(for: .off) == "off")
        #expect(KeyBarAccessibility.value(for: .armed) == "on for the next key")
        #expect(KeyBarAccessibility.value(for: .locked) == "locked")
    }

    @Test func textMacrosSayWhatTheyType() {
        #expect(label(.text("/clear", enter: true), visible: "/clear⏎") == "Types /clear and presses Enter")
        #expect(label(.text("git status", enter: false)) == "Types git status")
        // One character is a key, in effect.
        #expect(label(.text(":", enter: false), visible: ":") == "Colon")
        #expect(label(.text("y", enter: true)) == "Types y and presses Enter")
        #expect(label(.text("", enter: true)) == "Enter")
    }

    @Test func macrosThatCannotBeSpokenGoByTheirLabel() {
        let escape = KeyBarAccessibility.describe(.text("\u{1b}[200~", enter: false), visibleLabel: "Paste start")
        #expect(escape.label == "Paste start")
        #expect(escape.hint == "Types a stored text")
        let long = String(repeating: "a", count: KeyBarAccessibility.spokenTextLimit + 1)
        let macro = KeyBarAccessibility.describe(.text(long, enter: true), visibleLabel: "⏎⏎")
        #expect(macro.label == "Text macro")
        #expect(macro.hint == "Types a stored text and presses Enter")
        #expect(!macro.label.contains(long))
    }

    @Test func sequencesAndAppActions() {
        let steps: [TerminalAction] = [.key(KeyEvent(.character("b"), modifiers: .control)), .key(KeyEvent(.character("1")))]
        let named = KeyBarAccessibility.describe(.sequence(steps), visibleLabel: "Tab 1")
        #expect(named.label == "Tab 1")
        #expect(named.hint == "Sends a sequence of 2 steps")
        #expect(label(.sequence(steps), visible: "⇥") == "Key sequence")
        #expect(label(.paste, visible: "📋") == "Paste")
        #expect(label(.voice, visible: "🎤") == "Dictate")
        #expect(label(.voiceLanguageToggle) == "Voice language")
        #expect(label(.switchSession(.next)) == "Next session")
        #expect(label(.switchSession(.previous)) == "Previous session")
        #expect(label(.switchSession(.index(3))) == "Session 3")
        #expect(label(.openSessionPicker) == "Sessions")
    }

    @Test func everyButtonOfEveryPresetKeyBarHasASpokenName() {
        for keyBar in Presets.keyBarPresets {
            var issues: [ConfigIssue] = []
            let model = KeyBarModel(
                keyBar: keyBar, zellijActions: Presets.defaultConfiguration.zellijActions, issues: &issues)
            for item in model.pages.flatMap(\.items) {
                let spoken = KeyBarAccessibility.describe(item)
                #expect(KeyBarAccessibility.isSpeakable(spoken.label), "\(keyBar.id): “\(item.label)” → “\(spoken.label)”")
            }
        }
    }

    @Test func pageButton() {
        #expect(KeyBarAccessibility.pageButton(index: 0, count: 3).value == "Page 1 of 3")
        #expect(KeyBarAccessibility.pageButton(index: 0, count: 0).value == "")
    }
}

@Suite struct TerminalAccessibilityTests {
    private func rows(_ texts: [String]) -> [TerminalTextRow] {
        texts.enumerated().map { index, text in
            TerminalTextRow(row: index, text: text, columns: Array(0..<text.count), wrapsToNextRow: false)
        }
    }

    @Test func label() {
        #expect(TerminalAccessibility.label(sessionName: "Dev box") == "Terminal, Dev box")
        #expect(TerminalAccessibility.label(sessionName: "") == "Terminal")
    }

    @Test func theCursorRowAndTheLinesAboveIt() {
        let screen = rows(["one", "two", "three", "four", "$ prompt", "", "status bar"])
        #expect(TerminalAccessibility.value(rows: screen, cursorRow: 4, lineLimit: 3) == "three\nfour\n$ prompt")
        // Blank rows are skipped, not counted.
        #expect(TerminalAccessibility.value(rows: screen, cursorRow: 5, lineLimit: 2) == "four\n$ prompt")
    }

    @Test func withoutTextAtTheCursorTheLastLinesOfTheScreen() {
        let screen = rows(["", "", "hello", "world"])
        #expect(TerminalAccessibility.value(rows: screen, cursorRow: 0, lineLimit: 4) == "hello\nworld")
        #expect(TerminalAccessibility.value(rows: screen, cursorRow: nil, lineLimit: 1) == "world")
    }

    @Test func emptyScreen() {
        #expect(TerminalAccessibility.value(rows: [], cursorRow: 0) == "Empty screen")
        #expect(TerminalAccessibility.value(rows: rows(["", "   "]), cursorRow: 1) == "Empty screen")
    }

    @Test func framesAndPaddingAreNotSpoken() {
        let screen = rows(["┌──────────┐", "│  hello     world  │", "└──────────┘", "▀▀▀▀"])
        #expect(TerminalAccessibility.value(rows: screen, cursorRow: 3) == "│ hello world │")
    }

    @Test func longOutputIsCutToItsEnd() {
        let line = String(repeating: "x", count: 500)
        let value = TerminalAccessibility.value(rows: rows([line, line + "END"]), cursorRow: 1)
        #expect(value.count == TerminalAccessibility.characterLimit)
        #expect(value.hasSuffix("END"))
    }
}

@Suite struct ProfilePasswordOrphanTests {
    @Test func removedProfilesAreOrphans() {
        #expect(ProfilePasswordStore.orphanedProfileIDs(before: ["a", "b", "c"], after: ["c", "a"]) == ["b"])
        #expect(ProfilePasswordStore.orphanedProfileIDs(before: ["a", "b"], after: []) == ["a", "b"])
        #expect(ProfilePasswordStore.orphanedProfileIDs(before: [], after: ["a"]).isEmpty)
        #expect(ProfilePasswordStore.orphanedProfileIDs(before: ["a"], after: ["a", "b"]).isEmpty)
        // A hand-edited file may repeat an id; a renamed id is a removed one.
        #expect(ProfilePasswordStore.orphanedProfileIDs(before: ["a", "a", "old"], after: ["new"]) == ["a", "old"])
    }

    @Test func replacingTheConfigRemovesThePasswordsOfTheProfilesThatWent() async throws {
        let storage = InMemorySecretStorage()
        let store = ProfilePasswordStore(storage: storage)
        try await store.save("pw-kept", forProfileID: "kept")
        try await store.save("pw-gone", forProfileID: "gone")

        var before = Presets.defaultConfiguration
        before.profiles = [
            Profile(id: "kept", name: "Kept", host: "h", user: "u"), Profile(id: "gone", name: "Gone", host: "h", user: "u"),
            Profile(id: "never-saved", name: "No password", host: "h", user: "u"),
        ]
        var after = before
        after.profiles = [before.profiles[0], Profile(id: "new", name: "New", host: "h", user: "u")]

        let orphans = ProfilePasswordStore.orphanedProfileIDs(
            before: before.profiles.map(\.id), after: after.profiles.map(\.id))
        #expect(orphans == ["gone", "never-saved"])
        await store.deletePasswords(forProfileIDs: orphans)

        #expect(try await store.password(forProfileID: "kept") == "pw-kept")
        #expect(try await store.password(forProfileID: "gone") == nil)
        #expect(await storage.accounts == [ProfilePasswordStore.account(forProfileID: "kept")])
    }
}
