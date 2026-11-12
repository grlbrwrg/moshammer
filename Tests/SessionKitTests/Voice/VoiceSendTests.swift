import Foundation
import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct VoiceTranscriptTests {
    @Test func volatileIsReplacedAndFinalsAreAppended() {
        var t = VoiceTranscript()
        #expect(t.isEmpty)
        t.apply("hello", isFinal: false)
        t.apply("hello wor", isFinal: false)
        #expect(t.displayFinalized == "")
        #expect(t.displayVolatile == "hello wor")
        #expect(t.text == "hello wor")
        t.apply("Hello world.", isFinal: true)
        #expect(t.displayFinalized == "Hello world.")
        #expect(t.displayVolatile == "", "the final result replaces the tentative text: no duplicates")
        t.apply("next", isFinal: false)
        #expect(t.text == "Hello world. next")
        t.apply(" Next sentence. ", isFinal: true)
        #expect(t.text == "Hello world. Next sentence.")
        #expect(t.finalized == "Hello world. Next sentence. ", "segments are kept as delivered")
    }

    @Test func segmentsAreJoinedWithOneSpaceWhateverTheRecogniserSends() {
        var glued = VoiceTranscript()
        glued.apply("One.", isFinal: true)
        glued.apply("Two.", isFinal: true)
        #expect(glued.text == "One. Two.")
        var spaced = VoiceTranscript()
        spaced.apply("One. ", isFinal: true)
        spaced.apply(" Two.", isFinal: true)
        #expect(spaced.text == "One. Two.")
    }

    @Test func sealingKeepsTentativeWords() {
        var t = VoiceTranscript()
        t.apply("git rebase", isFinal: true)
        t.apply("minus minus continue", isFinal: false)
        t.sealVolatile()
        #expect(t.displayVolatile == "")
        #expect(t.text == "git rebase minus minus continue")
        t.sealVolatile()
        #expect(t.text == "git rebase minus minus continue")
        t.reset()
        #expect(t.isEmpty)
    }

    @Test func mixedLanguagesAreKeptVerbatim() {
        var t = VoiceTranscript()
        t.apply("Bitte mach einen git rebase auf main", isFinal: true)
        t.apply("and then run the tests – „schnell“!", isFinal: true)
        #expect(t.text == "Bitte mach einen git rebase auf main and then run the tests – „schnell“!")
    }
}

@Suite struct VoiceTextTests {
    @Test func normalizedCollapsesWhitespaceAndDropsControls() {
        #expect(VoiceText.normalized("  Hello   world \n") == "Hello world")
        #expect(VoiceText.normalized("a\r\nb\tc\u{a0}d") == "a b c d")
        #expect(VoiceText.normalized("x\u{1b}[201~y\u{7f}\u{0}") == "x[201~y")
        #expect(VoiceText.normalized(" \n ") == "")
        #expect(VoiceText.normalized("") == "")
        // No smart punctuation, no case changes, no translation.
        #expect(VoiceText.normalized("it's \"fine\" -- ok... Größe ÄÖÜ") == "it's \"fine\" -- ok... Größe ÄÖÜ")
        #expect(VoiceText.singleLine("one\ntwo\r\nthree") == "one two three")
    }

    @Test func reviewedKeepsTheUsersLinesAndTrimsTheEnds() {
        #expect(VoiceText.reviewed("\n  First line\r\nsecond  line\n\n") == "First line\nsecond  line")
        #expect(VoiceText.reviewed("a\tb\u{1b}c") == "a bc")
        #expect(VoiceText.reviewed("   ") == "")
        #expect(VoiceText.reviewed("keep ", trimming: false) == "keep ")
    }

    @Test func languageHelpers() {
        #expect(VoiceLanguage.de.toggled == .en)
        #expect(VoiceLanguage.en.toggled == .de)
        #expect(VoiceLanguage.de.shortLabel == "DE")
        #expect(VoiceLanguage.en.shortLabel == "EN")
        #expect(VoiceLanguage.de.localeIdentifier == "de-DE")
        #expect(VoiceLanguage.en.localeIdentifier == "en-US")
        #expect(VoiceLanguage.de.languageCode == "de")
    }
}

@Suite struct VoiceSendPlanTests {
    @Test func modeMapping() {
        #expect(VoiceSendPlan.automatic(transcript: " run the tests ", mode: .review) == nil)
        #expect(
            VoiceSendPlan.automatic(transcript: " run the tests ", mode: .autoSend)
                == VoiceSendPlan(text: "run the tests ", enter: false), "one trailing space, no Enter")
        #expect(
            VoiceSendPlan.automatic(transcript: "run the\ntests", mode: .autoSendEnter)
                == VoiceSendPlan(text: "run the tests", enter: true))
        #expect(VoiceSendPlan.automatic(transcript: "  ", mode: .autoSend) == nil)
        #expect(VoiceSendPlan.automatic(transcript: "", mode: .autoSendEnter) == nil, "never a bare Enter")
    }

    @Test func reviewedPlan() {
        #expect(VoiceSendPlan.reviewed(" a\nb ", enter: false) == VoiceSendPlan(text: "a\nb", enter: false))
        #expect(VoiceSendPlan.reviewed("x", enter: true) == VoiceSendPlan(text: "x", enter: true))
        #expect(VoiceSendPlan.reviewed(" \n", enter: true) == nil)
    }
}

/// Sending through a real engine-backed `InputController`.
@Suite struct VoiceSendTests {
    private let esc = "\u{1b}"

    private func make() throws -> (InputController, GhosttyTerminalEngine) {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        return (InputController(encoder: engine, confirmMultilinePaste: true), engine)
    }

    private func bytes(_ effects: [InputEffect]) -> [UInt8] {
        effects.reduce(into: []) { result, effect in
            if case .send(let bytes) = effect { result += bytes }
        }
    }

    private func text(_ effects: [InputEffect]) -> String {
        String(decoding: bytes(effects), as: UTF8.self)
    }

    @Test func plainTextWithoutBracketedPaste() throws {
        let (c, _) = try make()
        let effects = VoiceSend.effects(for: VoiceSendPlan(text: "git status ", enter: false), with: c)
        #expect(effects == [.send(Array("git status ".utf8))])
    }

    @Test func enterIsASeparateWriteAfterAShortDelay() throws {
        let (c, _) = try make()
        let effects = VoiceSend.effects(for: VoiceSendPlan(text: "ls -la", enter: true), with: c)
        #expect(effects == [.send(Array("ls -la".utf8)), .delay(VoiceSend.enterDelay), .send([0x0D])])
    }

    @Test func lineBreaksNeverRunALineWithoutBracketedPaste() throws {
        let (c, _) = try make()
        let plan = VoiceSendPlan(text: "echo one\nrm -rf x\r\necho three", enter: false)
        let effects = VoiceSend.effects(for: plan, with: c)
        #expect(text(effects) == "echo one rm -rf x echo three")
        #expect(!bytes(effects).contains(0x0D))
        #expect(!bytes(effects).contains(0x0A))
        // Multi-line never waits for the paste confirmation either: it was reviewed.
        #expect(effects.count == 1)
    }

    @Test func bracketedPasteKeepsLineBreaksInsideTheMarkers() throws {
        let (c, engine) = try make()
        engine.feed("\(esc)[?2004h")
        #expect(VoiceSend.isBracketedPasteActive(engine))
        let effects = VoiceSend.effects(for: VoiceSendPlan(text: "Erste Zeile\nsecond line", enter: true), with: c)
        guard effects.count == 3 else {
            Issue.record("expected paste, delay, enter: \(effects)")
            return
        }
        #expect(text([effects[0]]) == "\(esc)[200~Erste Zeile\nsecond line\(esc)[201~")
        #expect(effects[1] == .delay(VoiceSend.enterDelay))
        #expect(effects[2] == .send([0x0D]), "Enter comes after the end marker")

        engine.feed("\(esc)[?2004l")
        #expect(!VoiceSend.isBracketedPasteActive(engine))
    }

    @Test func bracketedPasteKeepsTheTrailingSpaceOfAutoSend() throws {
        let (c, engine) = try make()
        engine.feed("\(esc)[?2004h")
        let plan = try #require(VoiceSendPlan.automatic(transcript: "fix the bug", mode: .autoSend))
        #expect(text(VoiceSend.effects(for: plan, with: c)) == "\(esc)[200~fix the bug \(esc)[201~")
    }

    @Test func aDictationCannotEndTheBracketedPasteEarly() throws {
        let (c, engine) = try make()
        engine.feed("\(esc)[?2004h")
        // Not something speech produces, but the review field accepts any text.
        let plan = try #require(VoiceSendPlan.reviewed("a\(esc)[201~\nrm -rf x", enter: false))
        let out = text(VoiceSend.effects(for: plan, with: c))
        #expect(out.hasPrefix("\(esc)[200~"))
        #expect(out.hasSuffix("\(esc)[201~"))
        #expect(out.dropFirst(6).dropLast(6).contains(esc) == false)
    }

    @Test func stickyModifiersDoNotGarbleDictatedText() throws {
        for locked in [false, true] {
            var (c, _) = try make()
            _ = c.perform(.modifier(.ctrl), at: 0)
            if locked { _ = c.perform(.modifier(.ctrl), at: 0.1) }
            let before = c.modifierState
            #expect(before.ctrl == (locked ? .locked : .armed))

            let effects = VoiceSend.effects(for: VoiceSendPlan(text: "cat main.swift", enter: true), with: c)
            #expect(effects == [.send(Array("cat main.swift".utf8)), .delay(VoiceSend.enterDelay), .send([0x0D])])
            #expect(c.modifierState == before, "voice text neither uses nor consumes sticky modifiers")

            // The typing path would have sent Ctrl+C for the first letter.
            var typing = c
            #expect(bytes(typing.insertText("cat")).first == 0x03)
        }
    }

    @Test func emptyPlans() throws {
        let (c, _) = try make()
        #expect(VoiceSend.effects(for: VoiceSendPlan(text: "", enter: false), with: c).isEmpty)
        #expect(VoiceSend.effects(for: VoiceSendPlan(text: "", enter: true), with: c) == [.send([0x0D])])
    }

    @Test func unicodeGoesOutAsUTF8() throws {
        let (c, _) = try make()
        let effects = VoiceSend.effects(for: VoiceSendPlan(text: "Größe prüfen – „ok“", enter: false), with: c)
        #expect(text(effects) == "Größe prüfen – „ok“")
    }
}

@Suite struct VoiceLanguageSettingTests {
    /// The default config with two profiles, as a file with a setting from a newer build.
    private var toml: String {
        var configuration = Presets.defaultConfiguration
        configuration.profiles = [
            Profile(
                id: "devbox", name: "Dev box", host: "devbox.example", user: "alice",
                voice: VoiceSettings(language: .en, mode: .autoSend)),
            Profile(id: "pi", name: "Pi", host: "10.0.0.5", user: "pi"),
        ]
        return ConfigCodec.encode(configuration)
            .replacingOccurrences(of: "mode = \"auto_send\"\n", with: "mode = \"auto_send\"\nfuture_voice = 7\n")
    }

    @Test func toggleIsSavedPerProfileAndSurvivesAReload() throws {
        let toml = toml
        #expect(toml.contains("future_voice = 7"))
        let storage = InMemoryConfigStorage(["config.toml": toml])
        let store = ConfigStore(storage: storage)
        let loaded = try store.load().config.configuration
        #expect(loaded.profile(id: "devbox")?.voice.language == .en)

        let current = try #require(loaded.profile(id: "devbox")).voice.language
        let changed = try #require(VoiceLanguageSetting.setting(current.toggled, forProfile: "devbox", in: loaded))
        #expect(try store.save(changed) == .written(backedUp: true))

        let again = try store.load().config.configuration
        #expect(again.profile(id: "devbox")?.voice.language == .de)
        #expect(again.profile(id: "devbox")?.voice.mode == .autoSend, "the mode is untouched")
        #expect(again.profile(id: "pi")?.voice.language == .en, "other profiles are untouched")
        #expect(storage.snapshot["config.toml"]?.contains("language = \"de\"") == true)
        #expect(storage.snapshot["config.toml"]?.contains("future_voice = 7") == true, "unknown keys survive")
        #expect(storage.snapshot["config.toml.bak"] == toml)

        // And back.
        let back = try #require(VoiceLanguageSetting.setting(.en, forProfile: "devbox", in: again))
        try store.save(back)
        #expect(try store.load().config.configuration.profile(id: "devbox")?.voice.language == .en)
    }

    @Test func nothingToSave() throws {
        let loaded = try ConfigStore(storage: InMemoryConfigStorage(["config.toml": toml])).load().config.configuration
        #expect(VoiceLanguageSetting.setting(.en, forProfile: "devbox", in: loaded) == nil, "already English")
        #expect(VoiceLanguageSetting.setting(.de, forProfile: "gone", in: loaded) == nil, "no such profile")
    }
}
