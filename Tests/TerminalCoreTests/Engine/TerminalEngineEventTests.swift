import TerminalCore
import Testing

@Suite struct TerminalEngineEventTests {
    // MARK: Replies to the pty

    @Test func deviceStatusReportRepliesThroughPtyWrite() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)[3;7H\(esc)[6n")  // cursor position report
        #expect(events.events == [.ptyWrite(Array("\(esc)[3;7R".utf8))])

        events.clear()
        engine.feed("\(esc)[5n")  // operating status
        #expect(events.ptyText == "\(esc)[0n")
    }

    @Test func deviceAttributesAndModeQueriesReply() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)[c")
        #expect(events.ptyText == "\(esc)[?62;22c")

        events.clear()
        engine.feed("\(esc)[?2026$p")  // DECRQM: is synchronized output supported?
        #expect(events.ptyText == "\(esc)[?2026;2$y")
    }

    @Test func repliesInOneFeedAreCoalescedAndOrdered() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)[6n\(esc)[5n\u{07}\(esc)[6n")
        #expect(
            events.events == [
                .ptyWrite(Array("\(esc)[1;1R\(esc)[0n".utf8)),
                .bell,
                .ptyWrite(Array("\(esc)[1;1R".utf8)),
            ])
    }

    @Test func eventsStopWhenTheHandlerIsRemoved() throws {
        let (engine, events) = try makeEngine()
        engine.setEventHandler(nil)
        engine.feed("\(esc)[6n\u{07}")
        #expect(events.events.isEmpty)
        // Events are not queued for a later handler.
        engine.setEventHandler { events.record($0) }
        engine.feed("x")
        #expect(events.events.isEmpty)
    }

    @Test func handlerMayCallBackIntoTheEngine() throws {
        let engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
        let events = EventRecorder()
        engine.setEventHandler { [weak engine] event in
            events.record(event)
            // Would deadlock if the handler ran with the engine's lock held.
            if case .bell = event { engine?.feed("\(esc)]2;from handler\u{07}") }
        }
        engine.feed("\u{07}")
        #expect(events.events == [.bell, .titleChanged("from handler")])
    }

    // MARK: Title and bell

    @Test func titleChangeEvent() throws {
        let (engine, events) = try makeEngine()
        #expect(engine.title == "")
        engine.feed("\(esc)]2;build \u{2713} done\u{07}")
        #expect(events.events == [.titleChanged("build \u{2713} done")])
        #expect(engine.title == "build \u{2713} done")

        events.clear()
        engine.feed("\(esc)]0;second\(esc)\\")  // OSC 0 with ST terminator
        #expect(events.events == [.titleChanged("second")])
    }

    @Test func titleSplitAcrossFeeds() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]2;par")
        #expect(events.events.isEmpty)
        engine.feed("tial\u{07}")
        #expect(events.events == [.titleChanged("partial")])
    }

    @Test func titleIsNotReportedBackToTheProgram() throws {
        // CSI 21 t would let a program read back a title it set, which can be
        // used to inject input. libghostty keeps it off by default.
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]2;rm -rf ~\u{07}")
        events.clear()
        engine.feed("\(esc)[21t")
        #expect(events.events.isEmpty)
    }

    @Test func bellEvent() throws {
        let (engine, events) = try makeEngine()
        engine.feed("ding\u{07}")
        #expect(events.events == [.bell])
    }

    // MARK: Clipboard (OSC 52)

    @Test func osc52WriteProducesClipboardEvent() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]52;c;aGVsbG8gd29ybGQ=\u{07}")  // "hello world"
        #expect(
            events.events == [
                .clipboardWrite(TerminalClipboardWrite(target: .clipboard, payload: Array("hello world".utf8)))
            ])
        guard case .clipboardWrite(let write)? = events.events.first else { return }
        #expect(write.text == "hello world")
    }

    @Test func osc52WriteTargets() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]52;p;cHJpbWFyeQ==\(esc)\\")  // "primary"
        engine.feed("\(esc)]52;s;c2VsZWN0aW9u\(esc)\\")  // "selection"
        engine.feed("\(esc)]52;;ZGVmYXVsdA==\(esc)\\")  // "default": no target means clipboard
        #expect(
            events.events == [
                .clipboardWrite(TerminalClipboardWrite(target: .primary, payload: Array("primary".utf8))),
                .clipboardWrite(TerminalClipboardWrite(target: .selection, payload: Array("selection".utf8))),
                .clipboardWrite(TerminalClipboardWrite(target: .clipboard, payload: Array("default".utf8))),
            ])
    }

    @Test func osc52WriteIsBinarySafeAndUnicode() throws {
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]52;c;8J+Ygg==\u{07}")  // U+1F602
        guard case .clipboardWrite(let write)? = events.events.first else {
            Issue.record("no clipboard event")
            return
        }
        #expect(write.payload == [0xF0, 0x9F, 0x98, 0x82])
        #expect(write.text == "\u{1F602}")
    }

    @Test func clipboardWriteLimitIsSet() throws {
        let (engine, _) = try makeEngine()
        #expect(engine.clipboardWriteMaxBytes == 1 << 20)
        let small = try GhosttyTerminalEngine(cols: 80, rows: 24, clipboardWriteMaxBytes: 4096)
        #expect(small.clipboardWriteMaxBytes == 4096)
    }

    /// OSC 52 is not covered by the Kitty limit: a large write still arrives as
    /// one event, and the host's `ClipboardGate` applies the size rule.
    @Test func largeOSC52WriteArrivesWhole() throws {
        let (engine, events) = try makeEngine()
        let payload = String(repeating: "QUJD", count: 50_000)  // "ABC" × 50 000 = 150 000 bytes
        engine.feed("\(esc)]52;c;\(payload)\u{07}")
        guard case .clipboardWrite(let write)? = events.events.first else {
            Issue.record("no clipboard event")
            return
        }
        #expect(write.payload?.count == 150_000)
    }

    /// Security rule (CLAUDE.md): clipboard read requests are never honoured.
    @Test func osc52ReadQueryIsRefused() throws {
        let (engine, events) = try makeEngine()
        // Put something on the "clipboard" first so a leak would be visible.
        engine.feed("\(esc)]52;c;c2VjcmV0\u{07}")  // "secret"
        events.clear()

        for target in ["c", "p", "s", ""] {
            engine.feed("\(esc)]52;\(target);?\u{07}")
            engine.feed("\(esc)]52;\(target);?\(esc)\\")
        }
        #expect(events.events.isEmpty, "no reply to the pty and no event of any kind")
        #expect(events.ptyText == "")

        // The parser is still in a sane state afterwards.
        engine.feed("\(esc)[6n")
        #expect(events.ptyText == "\(esc)[1;1R")
    }

    @Test func kittyClipboardReadIsRefusedWithoutData() throws {
        // OSC 5522 reads are answered with a refusal status by the library;
        // the reply must never carry clipboard data or produce a host event.
        let (engine, events) = try makeEngine()
        engine.feed("\(esc)]5522;type=read;dGV4dC9wbGFpbg==\(esc)\\")
        for event in events.events {
            guard case .ptyWrite(let bytes) = event else {
                Issue.record("unexpected event \(event)")
                continue
            }
            let reply = String(decoding: bytes, as: UTF8.self)
            #expect(reply.contains("EPERM") || reply.contains("ENOSYS"), "got \(visible(bytes) ?? "")")
            #expect(!reply.contains("status=DATA"))
        }
    }

    // MARK: Synchronized output

    @Test func synchronizedOutputBeginAndEndAreObservable() throws {
        let (engine, _) = try makeEngine()
        let state = try engine.makeRenderState()
        engine.feed("before")
        state.update()
        state.markClean()
        #expect(!engine.modes.synchronizedOutput)
        #expect(!engine.isRenderHeld)

        engine.feed("\(esc)[?2026h\(esc)[2J\(esc)[Hhalf a fr")
        #expect(engine.modes.synchronizedOutput)
        #expect(engine.isRenderHeld)
        // The renderer keeps the previous frame.
        #expect(state.update() == .held)
        #expect(state.dirty == .none)
        #expect(state.rows()[0].text == "before")

        engine.feed("ame\(esc)[?2026l")
        #expect(!engine.modes.synchronizedOutput)
        #expect(!engine.isRenderHeld)
        #expect(state.update() == .updated)
        #expect(state.dirty != .none)
        #expect(state.rows()[0].text == "half a frame")
    }

    @Test func renderHoldCanBeIgnoredAndTimesOut() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)[?2026hheld")
        let state = try engine.makeRenderState()
        #expect(state.update(honoringRenderHold: false) == .updated)
        #expect(state.rows()[0].text == "held")

        // With a zero timeout a hold never blocks rendering, but the mode is
        // still reported.
        let (impatient, _) = try makeEngine(renderHoldTimeout: .zero)
        impatient.feed("\(esc)[?2026hstuck")
        #expect(impatient.modes.synchronizedOutput)
        #expect(!impatient.isRenderHeld)
        let impatientState = try impatient.makeRenderState()
        #expect(impatientState.update() == .updated)
        #expect(impatientState.rows()[0].text == "stuck")
    }

    @Test func resizeEndsARenderHold() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)[?2026h")
        #expect(engine.isRenderHeld)
        try engine.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        #expect(!engine.isRenderHeld)
    }

    // MARK: Modes

    @Test func modeQueries() throws {
        let (engine, _) = try makeEngine()
        #expect(engine.modes == TerminalModes())

        engine.feed("\(esc)[?2004h\(esc)[?1h\(esc)[?1004h\(esc)[?1002h\(esc)[?1006h\(esc)[>5u")
        var modes = engine.modes
        #expect(modes.bracketedPaste)
        #expect(modes.applicationCursorKeys)
        #expect(modes.focusEvents)
        #expect(modes.mouseTracking == .button)
        #expect(modes.mouseFormat == .sgr)
        #expect(modes.kittyKeyboardFlags == [.disambiguate, .reportAlternates])
        #expect(!modes.alternateScreen)
        #expect(!modes.synchronizedOutput)

        engine.feed("\(esc)[?2004l\(esc)[?1l\(esc)[?1004l\(esc)[?1002l\(esc)[?1006l\(esc)[<u")
        modes = engine.modes
        #expect(modes == TerminalModes())

        engine.feed("\(esc)[?9h")
        #expect(engine.modes.mouseTracking == .x10)
        engine.feed("\(esc)[?9l\(esc)[?1000h")
        #expect(engine.modes.mouseTracking == .normal)
        engine.feed("\(esc)[?1000l\(esc)[?1003h\(esc)[?1016h")
        #expect(engine.modes.mouseTracking == .any)
        #expect(engine.modes.mouseFormat == .sgrPixels)
    }

    // MARK: Concurrency

    @Test func feedingAndRenderingFromDifferentThreads() async throws {
        let (engine, events) = try makeEngine(cols: 80, rows: 24)
        let line = "\(esc)[32mline\(esc)[0m of output that scrolls \u{65E5}\u{672C}\(esc)[6n\r\n"
        let chunk = Array(String(repeating: line, count: 200).utf8)

        let feeder = Task.detached {
            for _ in 0..<100 { engine.feed(chunk) }
        }
        let resizer = Task.detached {
            for index in 0..<200 {
                try? engine.resize(cols: 60 + index % 40, rows: 20 + index % 10, cellWidthPx: 8, cellHeightPx: 16)
                _ = engine.encodeKey(KeyEvent(.arrowUp))
                _ = engine.modes
                await Task.yield()
            }
        }
        // The render state lives on this task only.
        let state = try engine.makeRenderState()
        var frames = 0
        while !feeder.isCancelled, frames < 300 {
            state.update()
            state.forEachRow(dirtyOnly: true) { row in
                #expect(row.cells.count == state.size.cols)
            }
            state.markClean()
            frames += 1
            await Task.yield()
        }
        await feeder.value
        await resizer.value
        state.update()
        #expect(state.rows().count == state.size.rows)
        // 100 * 200 cursor position reports came back.
        let replies = events.events.reduce(0) { count, event in
            guard case .ptyWrite(let bytes) = event else { return count }
            return count + bytes.count(where: { $0 == UInt8(ascii: "R") })
        }
        #expect(replies == 20_000)
    }
}
