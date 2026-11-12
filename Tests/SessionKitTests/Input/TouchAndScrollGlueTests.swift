import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct TouchTrackerTests {
    private func touch(_ id: Int, _ x: Double, _ y: Double) -> TouchTracker.Touch {
        TouchTracker.Touch(id: id, location: GesturePoint(x: x, y: y))
    }

    @Test func oneFingerSequence() {
        var tracker = TouchTracker()
        let began = tracker.began([touch(1, 100, 200)], at: 1.0)
        #expect(began == TouchSample(.began, location: GesturePoint(x: 100, y: 200), fingerCount: 1, timestamp: 1.0))
        let moved = tracker.moved([touch(1, 110, 230)], at: 1.05)
        #expect(moved?.phase == .moved)
        #expect(moved?.translation == GesturePoint(x: 10, y: 30))
        #expect(moved?.location == GesturePoint(x: 110, y: 230))
        let ended = tracker.ended([touch(1, 110, 240)], at: 1.1)
        #expect(ended?.phase == .ended)
        #expect(ended?.translation == GesturePoint(x: 10, y: 40))
        #expect(ended?.fingerCount == 1)
        #expect(!tracker.isTracking)
        // A new sequence starts from zero.
        let again = tracker.began([touch(2, 5, 5)], at: 2)
        #expect(again?.phase == .began)
        #expect(again?.translation == .zero)
    }

    @Test func secondFingerDoesNotMakeTheTranslationJump() {
        var tracker = TouchTracker()
        _ = tracker.began([touch(1, 100, 100)], at: 0)
        _ = tracker.moved([touch(1, 100, 120)], at: 0.02)
        let landed = tracker.began([touch(2, 300, 400)], at: 0.03)
        #expect(landed?.phase == .moved)
        #expect(landed?.fingerCount == 2)
        #expect(landed?.translation == GesturePoint(x: 0, y: 20))
        // Both fingers move by 10: the pair moved by 10.
        let both = tracker.moved([touch(1, 100, 130), touch(2, 300, 410)], at: 0.04)
        #expect(both?.translation == GesturePoint(x: 0, y: 30))
        // One lifts: still the same sequence, no jump.
        let lifted = tracker.ended([touch(2, 300, 410)], at: 0.05)
        #expect(lifted?.phase == .moved)
        #expect(lifted?.fingerCount == 1)
        #expect(lifted?.translation == GesturePoint(x: 0, y: 30))
        let ended = tracker.ended([touch(1, 100, 130)], at: 0.06)
        #expect(ended?.phase == .ended)
        #expect(ended?.fingerCount == 1)
    }

    @Test func cancelEndsTheSequenceAndIgnoresLeftoverFingers() {
        var tracker = TouchTracker()
        _ = tracker.began([touch(1, 0, 0), touch(2, 50, 0)], at: 0)
        let cancelled = tracker.cancelled(at: 0.1)
        #expect(cancelled?.phase == .cancelled)
        #expect(cancelled?.fingerCount == 2)
        let moved = tracker.moved([touch(1, 10, 10)], at: 0.2)
        let ended = tracker.ended([touch(1, 10, 10)], at: 0.3)
        let again = tracker.cancelled(at: 0.4)
        let nothing = tracker.began([], at: 0.5)
        #expect(moved == nil)
        #expect(ended == nil)
        #expect(again == nil)
        #expect(nothing == nil)
    }

    @Test func verticalVelocityOverTheTrailingWindow() {
        var tracker = TouchTracker()
        _ = tracker.began([touch(1, 0, 0)], at: 0)
        // 1000 pt/s downwards.
        for step in 1...20 { _ = tracker.moved([touch(1, 0, Double(step) * 10)], at: Double(step) * 0.01) }
        #expect(abs(tracker.verticalVelocity(at: 0.2) - 1000) < 1)
        // Resting before lifting: no momentum.
        #expect(tracker.verticalVelocity(at: 0.5) == 0)
        var still = TouchTracker()
        _ = still.began([touch(1, 0, 0)], at: 0)
        #expect(still.verticalVelocity(at: 0.01) == 0)
    }

    @Test func drivesTheGestureRecognizer() {
        var tracker = TouchTracker()
        var recognizer = GestureRecognizer(doubleTapEnabled: false)
        var events: [GestureEvent] = []
        func feed(_ sample: TouchSample?) { if let sample { events += recognizer.handle(sample) } }

        // Two-finger tap, fingers landing and lifting a few milliseconds apart.
        feed(tracker.began([touch(1, 100, 100)], at: 0))
        feed(tracker.began([touch(2, 160, 100)], at: 0.01))
        feed(tracker.ended([touch(1, 100, 100)], at: 0.08))
        feed(tracker.ended([touch(2, 160, 101)], at: 0.09))
        #expect(events == [.twoFingerTap(GesturePoint(x: 100, y: 100))])

        // Two-finger swipe to the left.
        events = []
        feed(tracker.began([touch(1, 300, 100), touch(2, 300, 160)], at: 1))
        for step in 1...8 {
            let x = 300 - Double(step) * 12
            feed(tracker.moved([touch(1, x, 100), touch(2, x, 160)], at: 1 + Double(step) * 0.01))
        }
        feed(tracker.ended([touch(1, 204, 100), touch(2, 204, 160)], at: 1.1))
        #expect(events == [.swipe(.left, fingers: 2)])

        // One-finger vertical drag scrolls and never swipes, even when it drifts sideways.
        events = []
        feed(tracker.began([touch(1, 100, 100)], at: 2))
        feed(tracker.moved([touch(1, 102, 130)], at: 2.02))
        feed(tracker.moved([touch(1, 190, 160)], at: 2.04))
        feed(tracker.ended([touch(1, 190, 160)], at: 2.05))
        #expect(events.first == .scrollBegan(location: GesturePoint(x: 100, y: 100), timestamp: 2.02))
        #expect(events.last == .scrollEnded)
        #expect(!events.contains { if case .swipe = $0 { true } else { false } })
    }
}

@Suite struct ScrollbackIndicatorTests {
    @Test func hiddenAtTheBottom() {
        let live = ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 500, offset: 476, visibleRows: 24))
        #expect(!live.isVisible)
        #expect(live.rowsFromBottom == 0)
        #expect(!ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 24, offset: 0, visibleRows: 24)).isVisible)
        // Never negative, whatever the engine reports mid-resize.
        #expect(ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 10, offset: 0, visibleRows: 24)).rowsFromBottom == 0)
    }

    @Test func visibleWithALineCountWhenScrolledUp() {
        let up = ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 500, offset: 434, visibleRows: 24))
        #expect(up.isVisible)
        #expect(up.rowsFromBottom == 42)
        #expect(up.label == "↓ 42 lines")
        #expect(ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 25, offset: 0, visibleRows: 24)).label == "↓ 1 line")
    }

    @Test func onlySentInputSnapsBack() {
        #expect(ScrollbackIndicator.snapsToBottom([.send([0x61])]))
        #expect(ScrollbackIndicator.snapsToBottom([.modifierStateChanged(.allOff), .send([0x03])]))
        #expect(!ScrollbackIndicator.snapsToBottom([]))
        #expect(!ScrollbackIndicator.snapsToBottom([.modifierStateChanged(StickyModifierState(ctrl: .armed))]))
        #expect(!ScrollbackIndicator.snapsToBottom([.requestPaste]))
        #expect(!ScrollbackIndicator.snapsToBottom([.scrollViewport(rows: -3)]))
        #expect(!ScrollbackIndicator.snapsToBottom([.wheelUnavailable, .startVoice]))
    }

    @Test func engineScrollbackRoundTrip() throws {
        let engine = try GhosttyTerminalEngine(cols: 20, rows: 5)
        for line in 1...30 { engine.feed("line \(line)\r\n") }
        #expect(!ScrollbackIndicator(scrollbar: engine.scrollbar).isVisible)
        engine.scrollViewport(byRows: -7)
        let up = ScrollbackIndicator(scrollbar: engine.scrollbar)
        #expect(up.rowsFromBottom == 7)
        engine.scrollViewportToBottom()
        #expect(!ScrollbackIndicator(scrollbar: engine.scrollbar).isVisible)
    }
}

@Suite struct PasteGlueTests {
    @Test func emptyClipboard() {
        let controller = InputController(encoder: RecordingEncoder())
        #expect(PasteRequest.evaluate(nil, with: controller) == .empty)
        #expect(PasteRequest.evaluate("", with: controller) == .empty)
    }

    @Test func singleLineIsSentAtOnce() {
        let encoder = RecordingEncoder()
        let controller = InputController(encoder: encoder)
        #expect(PasteRequest.evaluate("ls -la", with: controller) == .send([.send(Array("ls -la".utf8))]))
        encoder.bracketedPaste = true
        #expect(PasteRequest.evaluate("ls", with: controller) == .send([.send(Array("[200~ls[201~".utf8))]))
    }

    @Test func multilineAsksPerProfileSetting() {
        let asking = InputController(encoder: RecordingEncoder(), confirmMultilinePaste: true)
        guard case .confirm(let confirmation) = PasteRequest.evaluate("one\ntwo\nthree\n", with: asking) else {
            Issue.record("multi-line paste must ask")
            return
        }
        #expect(confirmation.title == "Paste 3 lines?")
        #expect(confirmation.message.contains("3 lines (14 characters)"))
        #expect(confirmation.message.contains("line break"))
        // The alert never shows the clipboard text.
        #expect(!confirmation.message.contains("two"))
        #expect(!confirmation.title.contains("one"))
        #expect(confirmation.confirmLabel == "Paste")

        // After the user confirmed, the text goes out unchanged through the engine's encoder.
        #expect(asking.paste("one\ntwo\nthree\n", confirmed: true) == .send([.send(Array("one\ntwo\nthree\n".utf8))]))

        let direct = InputController(encoder: RecordingEncoder(), confirmMultilinePaste: false)
        #expect(PasteRequest.evaluate("one\ntwo", with: direct) == .send([.send(Array("one\ntwo".utf8))]))
    }

    @Test func confirmationWording() {
        let multi = PasteConfirmation(concerns: [.multiline], lineCount: 2, characterCount: 9)
        #expect(multi.title == "Paste 2 lines?")
        let unsafeOnly = PasteConfirmation(concerns: [.unsafe], lineCount: 1, characterCount: 1)
        #expect(unsafeOnly.title == "Paste this text?")
        #expect(unsafeOnly.message.contains("1 line (1 character)"))
        #expect(unsafeOnly.message.contains("without Enter"))
        let both = PasteConfirmation(concerns: [.multiline, .unsafe], lineCount: 4, characterCount: 80)
        #expect(both.message.contains("line break"))
        #expect(both.message.contains("bracketed paste"))
    }

    @Test func bracketedPasteEndMarkerAsksEvenOnOneLine() throws {
        let engine = try GhosttyTerminalEngine(cols: 20, rows: 5)
        let controller = InputController(encoder: engine)
        guard case .confirm = PasteRequest.evaluate("x\u{1b}[201~rm -rf", with: controller) else {
            Issue.record("a paste with the bracketed-paste end marker must ask")
            return
        }
        // Bracketed paste once the remote program asked for it.
        engine.feed("\u{1b}[?2004h")
        guard case .send(let effects) = PasteRequest.evaluate("hello", with: controller), case .send(let bytes)? = effects.first
        else {
            Issue.record("a plain paste is sent")
            return
        }
        #expect(String(decoding: bytes, as: UTF8.self) == "\u{1b}[200~hello\u{1b}[201~")
    }
}

@Suite struct ThemeColorsTests {
    @Test func presetThemesMap() throws {
        let dracula = try #require(TerminalThemeColors(theme: Presets.dracula))
        #expect(dracula.foreground == TerminalColor(rgb: 0xF8F8F2))
        #expect(dracula.background == TerminalColor(rgb: 0x282A36))
        #expect(dracula.cursor == TerminalColor(rgb: 0xF8F8F2))
        #expect(dracula.palette?.count == 16)
        #expect(dracula.palette?[1] == TerminalColor(rgb: 0xFF5555))
        for theme in Presets.themes { #expect(TerminalThemeColors(theme: theme)?.palette256?.count == 256) }
    }

    @Test func palette256IsTheXtermCubeAfterTheThemeColours() throws {
        let palette = try #require(TerminalThemeColors(theme: Presets.dracula)?.palette256)
        #expect(palette[0] == TerminalColor(rgb: 0x21222C))
        #expect(palette[16] == TerminalColor(rgb: 0x000000))
        #expect(palette[21] == TerminalColor(rgb: 0x0000FF))
        #expect(palette[196] == TerminalColor(rgb: 0xFF0000))
        #expect(palette[231] == TerminalColor(rgb: 0xFFFFFF))
        #expect(palette[232] == TerminalColor(rgb: 0x080808))
        #expect(palette[255] == TerminalColor(rgb: 0xEEEEEE))
        // The engine accepts it.
        let engine = try GhosttyTerminalEngine(cols: 10, rows: 2)
        try engine.setPalette(palette)
    }

    @Test func brokenThemesDegrade() {
        var theme = Presets.dracula
        theme.palette = Array(theme.palette.prefix(8))
        theme.cursor = "nope"
        let colors = TerminalThemeColors(theme: theme)
        #expect(colors != nil)
        #expect(colors?.palette == nil)
        #expect(colors?.palette256 == nil)
        #expect(colors?.cursor == nil)
        theme.background = "#12"
        #expect(TerminalThemeColors(theme: theme) == nil)
    }
}
