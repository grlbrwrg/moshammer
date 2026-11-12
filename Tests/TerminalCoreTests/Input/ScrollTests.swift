import TerminalCore
import Testing

@Suite struct ScrollTranslatorTests {
    /// Slow events (well under `slowVelocity`), so no acceleration.
    private func feed(_ translator: inout ScrollTranslator, _ deltas: [Double], start: Double = 0, cellHeight: Double = 17) -> [Int] {
        translator.began(at: start)
        return deltas.enumerated().map { i, d in
            translator.changed(deltaY: d, at: start + Double(i + 1), cellHeight: cellHeight)
        }
    }

    @Test func fractionsAccumulateAcrossEvents() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(mode: .wheel, pointsPerStep: 20))
        #expect(feed(&t, [7, 7, 7, 19, 40, 1]) == [0, 0, 1, 1, 2, 0])
    }

    @Test func naturalDirection() {
        #expect(ScrollTranslator.naturalScrolling)
        var t = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 10))
        // Finger down → up (older output) → positive.
        #expect(feed(&t, [25]) == [2])
        #expect(feed(&t, [-25]) == [-2])
    }

    @Test func reversalKeepsTheSignedRemainder() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 20))
        // Jitter around zero never produces a step.
        #expect(feed(&t, [15, -15, 15, -15, 4]) == [0, 0, 0, 0, 0])
        // -19 + 19 + 5 = 5: no step; then 15 more = 20: one step.
        #expect(feed(&t, [-19, 19, 5, 15]) == [0, 0, 0, 1])
    }

    @Test func resetAtGestureEnd() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 20))
        #expect(feed(&t, [15]) == [0])
        t.ended()
        #expect(feed(&t, [15]) == [0], "the earlier 15 pt were dropped")
        // began() alone also resets.
        #expect(feed(&t, [15]) == [0])
    }

    @Test func accelerationFollowsVelocity() {
        let config = ScrollConfiguration(pointsPerStep: 10, acceleration: 2)
        let t = ScrollTranslator(configuration: config)
        #expect(t.multiplier(forVelocity: 0) == 1)
        #expect(t.multiplier(forVelocity: ScrollTranslator.slowVelocity) == 1)
        #expect(t.multiplier(forVelocity: 900) == 1.5)
        #expect(t.multiplier(forVelocity: ScrollTranslator.fastVelocity) == 2)
        #expect(t.multiplier(forVelocity: 10_000) == 2)

        var fast = ScrollTranslator(configuration: config)
        fast.began(at: 0)
        // 40 pt in 10 ms = 4000 pt/s → ×2 → 80 pt → 8 steps.
        #expect(fast.changed(deltaY: 40, at: 0.01, cellHeight: 17) == 8)
        // 40 pt in 1 s = 40 pt/s → ×1 → 4 steps.
        #expect(fast.changed(deltaY: 40, at: 1.01, cellHeight: 17) == 4)

        var linear = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 10, acceleration: 1))
        linear.began(at: 0)
        #expect(linear.changed(deltaY: 40, at: 0.01, cellHeight: 17) == 4)
    }

    @Test func sameTimestampReusesLastVelocity() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 10, acceleration: 2))
        t.began(at: 0)
        #expect(t.changed(deltaY: 40, at: 0.01, cellHeight: 17) == 8)
        #expect(t.changed(deltaY: 10, at: 0.01, cellHeight: 17) == 2, "no new time: keep the fast velocity")
    }

    @Test func stepsPerEventAreCapped() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(pointsPerStep: 1, maxStepsPerEvent: 5))
        #expect(feed(&t, [100, -100]) == [5, -5])
    }

    @Test func scrollbackUsesCellHeight() {
        var t = ScrollTranslator(configuration: ScrollConfiguration(mode: .scrollback, pointsPerStep: 100))
        #expect(feed(&t, [34, 16, 1], cellHeight: 17) == [2, 0, 1])
        #expect(feed(&t, [100], cellHeight: 0) == [1], "no cell height: falls back to points per step")
    }
}

@Suite struct InputControllerScrollTests {
    @Test func wheelModeSendsOneEventPerStepAtTheCell() {
        let encoder = FakeEncoder()
        var c = InputController(encoder: encoder, scroll: ScrollConfiguration(mode: .wheel, pointsPerStep: 10))
        c.scrollBegan(at: 0)
        #expect(sent(c.scrollChanged(deltaY: 25, at: 1, cellHeight: 17, column: 4, row: 7)) == "{wheelUp}{wheelUp}")
        #expect(sent(c.scrollChanged(deltaY: -15, at: 2, cellHeight: 17, column: 4, row: 7)) == "{wheelDown}")
        c.scrollEnded()
        #expect(encoder.mice == [
            .wheel(.wheelUp, column: 4, row: 7), .wheel(.wheelUp, column: 4, row: 7), .wheel(.wheelDown, column: 4, row: 7),
        ])
    }

    @Test func wheelUnavailableIsReportedOnceAndNeverSwitchesMode() {
        let encoder = FakeEncoder()
        encoder.mouseEnabled = false
        var c = InputController(encoder: encoder, scroll: ScrollConfiguration(mode: .wheel, pointsPerStep: 10))
        #expect(c.scroll(steps: 3, column: 0, row: 0) == [.wheelUnavailable])
        #expect(c.wheelUnavailable)
        #expect(c.scroll(steps: -2, column: 0, row: 0) == [], "only once")
        #expect(c.scrollConfiguration.mode == .wheel)
        #expect(encoder.keys.isEmpty, "no fallback to keys")

        encoder.mouseEnabled = true
        #expect(sent(c.scroll(steps: 1, column: 0, row: 0)) == "{wheelUp}")
        #expect(!c.wheelUnavailable)
        encoder.mouseEnabled = false
        #expect(c.scroll(steps: 1, column: 0, row: 0) == [.wheelUnavailable], "reported again after it worked")
    }

    @Test func wheelWithTheRealEngine() throws {
        let (engine, _) = try makeEngine()
        var c = InputController(encoder: engine, scroll: ScrollConfiguration(mode: .wheel))
        #expect(c.scroll(steps: 1, column: 2, row: 3) == [.wheelUnavailable])
        engine.feed("\(esc)[?1000h\(esc)[?1006h")
        #expect(sent(c.scroll(steps: 2, column: 2, row: 3)) == "^[[<64;3;4M^[[<64;3;4M")
        #expect(sent(c.scroll(steps: -1, column: 2, row: 3)) == "^[[<65;3;4M")
    }

    @Test func keysModeSendsTheConfiguredActionPerStepVerbatim() throws {
        let (engine, _) = try makeEngine()
        let mode = TerminalScrollMode.keys(up: .key(KeyEvent(.arrowUp, modifiers: .alt)), down: .key(KeyEvent(.pageDown)))
        var c = InputController(encoder: engine, scroll: ScrollConfiguration(mode: mode, pointsPerStep: 10))
        _ = c.perform(.modifier(.ctrl), at: 0)
        c.scrollBegan(at: 0)
        #expect(sent(c.scrollChanged(deltaY: 20, at: 1, cellHeight: 17, column: 0, row: 0)) == "^[[1;3A^[[1;3A")
        #expect(sent(c.scrollChanged(deltaY: -10, at: 2, cellHeight: 17, column: 0, row: 0)) == "^[[6~")
        #expect(c.modifierState.ctrl == .armed, "scroll keys do not use or consume sticky modifiers")
    }

    @Test func scrollbackModeEmitsViewportScrolls() {
        var c = InputController(encoder: FakeEncoder(), scroll: ScrollConfiguration(mode: .scrollback))
        c.scrollBegan(at: 0)
        #expect(c.scrollChanged(deltaY: 40, at: 1, cellHeight: 20, column: 0, row: 0) == [.scrollViewport(rows: -2)])
        #expect(c.scrollChanged(deltaY: -19, at: 2, cellHeight: 20, column: 0, row: 0) == [])
        #expect(c.scrollChanged(deltaY: -1, at: 3, cellHeight: 20, column: 0, row: 0) == [.scrollViewport(rows: 1)])
    }

    @Test func scrollbackDrivesTheEngine() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 3)
        for i in 0..<10 { engine.feed("line \(i)\r\n") }
        var c = InputController(encoder: engine, scroll: ScrollConfiguration(mode: .scrollback))
        c.scrollBegan(at: 0)
        for case .scrollViewport(let rows) in c.scrollChanged(deltaY: 34, at: 1, cellHeight: 17, column: 0, row: 0) {
            engine.scrollViewport(byRows: rows)
        }
        #expect(!engine.scrollbar.isAtBottom)
        #expect(engine.text(inViewportRows: 0..<1).first?.text == "line 6")
    }
}
