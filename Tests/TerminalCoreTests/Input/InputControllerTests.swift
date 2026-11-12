import TerminalCore
import Testing

@Suite struct StickyModifierTests {
    private func make() -> (InputController, FakeEncoder) {
        let encoder = FakeEncoder()
        return (InputController(encoder: encoder), encoder)
    }

    @Test func tapArmsOneShotThatClearsAfterOneKey() {
        var (c, _) = make()
        #expect(c.perform(.modifier(.ctrl), at: 0) == [.modifierStateChanged(StickyModifierState(ctrl: .armed))])
        #expect(c.modifierState.ctrl == .armed)
        #expect(sent(c.perform(.key(KeyEvent("a")), at: 1)) == "<C-a>")
        #expect(c.modifierState == .allOff)
        #expect(sent(c.perform(.key(KeyEvent("a")), at: 2)) == "<a>")
    }

    @Test func doubleTapLocksUntilTappedAgain() {
        var (c, _) = make()
        _ = c.perform(.modifier(.ctrl), at: 10)
        #expect(c.perform(.modifier(.ctrl), at: 10.2) == [.modifierStateChanged(StickyModifierState(ctrl: .locked))])
        #expect(sent(c.insertText("a")) == "<C-a>")
        #expect(sent(c.insertText("b")) == "<C-b>")
        #expect(c.modifierState.ctrl == .locked)
        #expect(c.perform(.modifier(.ctrl), at: 20) == [.modifierStateChanged(.allOff)])
        #expect(sent(c.insertText("a")) == "<a>")
    }

    @Test func doubleTapTimingBoundary() {
        var (c, _) = make()
        _ = c.perform(.modifier(.alt), at: 0)
        _ = c.perform(.modifier(.alt), at: InputController.defaultModifierDoubleTapInterval)
        #expect(c.modifierState.alt == .locked, "exactly at the interval still locks")

        var (late, _) = make()
        _ = late.perform(.modifier(.alt), at: 0)
        #expect(late.perform(.modifier(.alt), at: 0.36) == [.modifierStateChanged(.allOff)], "a slow second tap cancels")
        // And a third tap starts over as one-shot.
        _ = late.perform(.modifier(.alt), at: 0.5)
        #expect(late.modifierState.alt == .armed)
    }

    @Test func modifiersAreIndependentAndCombine() {
        var (c, _) = make()
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.perform(.modifier(.alt), at: 0.1)  // a different modifier: not a double tap
        #expect(c.modifierState == StickyModifierState(ctrl: .armed, alt: .armed))
        #expect(c.modifierState.activeModifiers == [.control, .alt])
        #expect(sent(c.perform(.key(KeyEvent(.arrowLeft)), at: 1)) == "<C-A-arrowLeft>")
        #expect(c.modifierState == .allOff)
    }

    @Test func lockedStaysWhileOneShotClears() {
        var (c, _) = make()
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.perform(.modifier(.ctrl), at: 0.1)
        _ = c.perform(.modifier(.shift), at: 1)
        let effects = c.perform(.key(KeyEvent("x")), at: 2)
        #expect(shown(effects) == [.send("<C-S-x>"), .other(.modifierStateChanged(StickyModifierState(ctrl: .locked)))])
    }

    @Test func eventModifiersUnionWithSticky() {
        var (c, _) = make()
        _ = c.perform(.modifier(.alt), at: 0)
        #expect(sent(c.perform(.key(KeyEvent("c", modifiers: .control)), at: 1)) == "<C-A-c>")
    }

    @Test func macrosSequencesAndOtherActionsNeitherUseNorConsume() {
        var (c, _) = make()
        _ = c.perform(.modifier(.ctrl), at: 0)
        #expect(shown(c.perform(.text("/clear", enter: true), at: 1)) == [.send("/clear<enter>")])
        #expect(sent(c.perform(.sequence([.key(KeyEvent("t", modifiers: .control)), .key(KeyEvent("l"))]), at: 1))
            == "<C-t><l>")
        #expect(c.perform(.paste, at: 1) == [.requestPaste])
        #expect(c.perform(.switchSession(.index(2)), at: 1) == [.switchSession(.index(2))])
        #expect(c.modifierState.ctrl == .armed)
    }

    @Test func clearModifiers() {
        var (c, _) = make()
        #expect(c.clearModifiers() == [])
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.perform(.modifier(.ctrl), at: 0.1)
        #expect(c.clearModifiers() == [.modifierStateChanged(.allOff)])
    }

    @Test func clearModifiersExceptKeepsTheStateOfTheOthers() {
        var (c, _) = make()
        #expect(c.clearModifiers(except: [.ctrl]) == [])
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.perform(.modifier(.ctrl), at: 0.1)  // locked
        _ = c.perform(.modifier(.alt), at: 0.2)  // armed
        #expect(c.modifierState == StickyModifierState(ctrl: .locked, alt: .armed))
        // Both still have a key: nothing changes, nothing is reported.
        #expect(c.clearModifiers(except: [.ctrl, .alt]) == [])
        // Alt lost its key.
        #expect(c.clearModifiers(except: [.ctrl]) == [.modifierStateChanged(StickyModifierState(ctrl: .locked))])
        #expect(c.modifierState == StickyModifierState(ctrl: .locked))
        // A cleared modifier starts from scratch: one tap arms it, it does not lock.
        _ = c.perform(.modifier(.alt), at: 0.25)
        #expect(c.modifierState.alt == .armed)
        #expect(c.clearModifiers(except: []) == [.modifierStateChanged(.allOff)])
    }

    @Test func nonInputActions() {
        var (c, _) = make()
        #expect(c.perform(.voice, at: 0) == [.startVoice])
        #expect(c.perform(.voiceLanguageToggle, at: 0) == [.toggleVoiceLanguage])
        #expect(c.perform(.openSessionPicker, at: 0) == [.openSessionPicker])
        #expect(c.perform(.openMenu, at: 0) == [.openMenu])
        #expect(c.perform(.sequence([.openMenu]), at: 0) == [.openMenu])
        #expect(c.perform(.switchSession(.next), at: 0) == [.switchSession(.next)])
        #expect(c.perform(.switchSession(.previous), at: 0) == [.switchSession(.previous)])
    }

    @Test func nestedSequencesExpandInOrderWithTheirOwnDelays() {
        var (c, _) = make()
        let inner = TerminalAction.sequence([.text("b", enter: false), .text("c", enter: false)], delay: .milliseconds(5))
        let outer = TerminalAction.sequence([.text("a", enter: false), inner, .paste, .text("d", enter: false)], delay: .milliseconds(20))
        #expect(shown(c.perform(outer, at: 0)) == [
            .send("a"), .other(.delay(.milliseconds(20))),
            .send("b"), .other(.delay(.milliseconds(5))), .send("c"), .other(.delay(.milliseconds(20))),
            .other(.requestPaste), .other(.delay(.milliseconds(20))),
            .send("d"),
        ])
    }
}

@Suite struct SoftKeyboardTests {
    private func make() -> (InputController, FakeEncoder) {
        let encoder = FakeEncoder()
        return (InputController(encoder: encoder), encoder)
    }

    @Test func newlineTabAndBackspaceAreKeys() {
        var (c, _) = make()
        #expect(sent(c.insertText("\n")) == "<enter>")
        #expect(sent(c.insertText("\r")) == "<enter>")
        #expect(sent(c.insertText("\r\n")) == "<enter>")
        #expect(sent(c.insertText("\t")) == "<tab>")
        #expect(sent(c.deleteBackward()) == "<backspace>")
        _ = c.perform(.modifier(.alt), at: 0)
        #expect(sent(c.deleteBackward()) == "<A-backspace>")
        #expect(c.modifierState == .allOff)
        #expect(c.insertText("") == [])
    }

    @Test func multiCharacterInsertionAppliesModifiersToTheFirstCharacterOnly() {
        var (c, _) = make()
        _ = c.perform(.modifier(.ctrl), at: 0)
        #expect(shown(c.insertText("Hello")) == [.send("<C-h><e><l><l><o>"), .other(.modifierStateChanged(.allOff))])

        // Locked: still only the first character of each insertion.
        _ = c.perform(.modifier(.alt), at: 1)
        _ = c.perform(.modifier(.alt), at: 1.1)
        #expect(sent(c.insertText("ok go")) == "<A-o><k>< ><g><o>")
        #expect(sent(c.insertText("x")) == "<A-x>")
        #expect(c.modifierState.alt == .locked)
    }

    @Test func ctrlLowercasesOnlyWithoutShift() {
        var (c, encoder) = make()
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.insertText("C")
        _ = c.perform(.modifier(.ctrl), at: 5)
        _ = c.perform(.modifier(.shift), at: 5)
        _ = c.insertText("C")
        _ = c.perform(.modifier(.alt), at: 9)
        _ = c.insertText("X")
        #expect(encoder.keys == [
            KeyEvent("c", modifiers: .control),
            KeyEvent("C", modifiers: [.control, .shift]),
            KeyEvent("X", modifiers: .alt),
        ])
    }

    @Test func textIsNeverTransformed() throws {
        let (engine, _) = try makeEngine()
        var c = InputController(encoder: engine)
        let typed = "it's \"quoted\" -- “smart” ‘x’ — ä 日本 👨‍👩‍👧"
        let effects = c.insertText(typed)
        #expect(effects == [.send(Array(typed.utf8))])
    }

    @Test func realEngineControlAndAlt() throws {
        let (engine, _) = try makeEngine()
        var c = InputController(encoder: engine)
        _ = c.perform(.modifier(.ctrl), at: 0)
        #expect(sent(c.insertText("cat")) == "<03>at")
        _ = c.perform(.modifier(.alt), at: 1)
        #expect(sent(c.insertText("\n")) == "^[<0D>")
        #expect(sent(c.deleteBackward()) == "<7F>")
    }

    @Test func kittyKeyboardProtocolIsRespectedForTypedText() throws {
        let (engine, _) = try makeEngine()
        var c = InputController(encoder: engine)
        engine.feed("\(esc)[>1u")
        _ = c.perform(.modifier(.ctrl), at: 0)
        #expect(sent(c.insertText("c")) == "^[[99;5u")
        #expect(sent(c.insertText("a")) == "a")
    }
}

@Suite struct PasteTests {
    @Test func confirmationMatrix() {
        let encoder = FakeEncoder()
        let asking = InputController(encoder: encoder, confirmMultilinePaste: true)
        let trusting = InputController(encoder: encoder, confirmMultilinePaste: false)

        // (text, concerns, line count)
        let cases: [(String, PasteConcerns, Int)] = [
            ("ls -la", [], 1),
            ("ls\n", [.multiline, .unsafe], 1),
            ("one\ntwo", [.multiline, .unsafe], 2),
            ("one\r\ntwo\r\nthree", [.multiline, .unsafe], 3),
            ("a\rb", [.multiline, .unsafe], 2),
            ("x\u{1b}[201~y", [.unsafe], 1),
        ]
        for (text, concerns, lines) in cases {
            #expect(InputController.pasteConcerns(text) == concerns, "\(text.debugDescription)")
            #expect(InputController.lineCount(text) == lines, "\(text.debugDescription)")
            if concerns.isEmpty {
                #expect(asking.paste(text) == .send([.send(Array("[paste:\(text)]".utf8))]))
            } else {
                #expect(asking.paste(text) == .needsConfirmation(concerns, lineCount: lines), "\(text.debugDescription)")
                #expect(asking.paste(text, confirmed: true) == .send([.send(Array("[paste:\(text)]".utf8))]))
            }
            #expect(trusting.paste(text) == .send([.send(Array("[paste:\(text)]".utf8))]), "setting off never asks")
        }
        #expect(asking.paste("") == .send([]))
        #expect(InputController.lineCount("") == 0)
    }

    @Test func bracketedPasteBytesFromTheEngine() throws {
        let (engine, _) = try makeEngine()
        let c = InputController(encoder: engine, confirmMultilinePaste: true)
        #expect(c.paste("echo hi") == .send([.send(Array("echo hi".utf8))]))
        #expect(c.paste("a\nb", confirmed: true) == .send([.send(Array("a\rb".utf8))]))

        engine.feed("\(esc)[?2004h")
        guard case .send(let effects) = c.paste("a\nb", confirmed: true) else {
            Issue.record("expected send")
            return
        }
        #expect(sent(effects) == "^[[200~a<0A>b^[[201~")
        #expect(c.paste("a\nb") == .needsConfirmation([.multiline, .unsafe], lineCount: 2),
                "multi-line still asks with bracketed paste: the setting is about line breaks")
    }

    @Test func pasteDoesNotTouchStickyModifiers() {
        var c = InputController(encoder: FakeEncoder())
        _ = c.perform(.modifier(.ctrl), at: 0)
        _ = c.paste("x")
        #expect(c.modifierState.ctrl == .armed)
    }
}
