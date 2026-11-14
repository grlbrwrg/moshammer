import Foundation
import Testing

@testable import SessionKit

@Suite struct WalkingScreenTests {
    @Test func aSummaryIsTheRowsBetweenTheMarkersJoined() {
        let screen = WalkingScreen(viewport: [
            "● Three primes above 100 are 101, 103, and 107.   ",
            "                                                  ",
            "  <<say                                           ",
            "  Three primes above one hundred are 101, 103, and",
            "  107.                                            ",
            "  Each is below 11 squared.                       ",
            "  say>>                                           ",
            "✻ Brewed for 8s · done 10:58 AM                   ",
        ])
        #expect(screen.summaries == ["Three primes above one hundred are 101, 103, and 107. Each is below 11 squared."])
        #expect(screen.activity == .idle)
    }

    @Test func aReplyThatIsOnlyASummaryStartsWithTheBullet() {
        let screen = WalkingScreen(viewport: ["● <<say", "  Done.", "  say>>"])
        #expect(screen.summaries == ["Done."])
    }

    @Test func anOpenBlockIsNotASummaryYet() {
        #expect(WalkingScreen(viewport: ["  <<say", "  Three primes above"]).summaries.isEmpty)
        // An end without a begin (the begin scrolled away) is nothing either.
        #expect(WalkingScreen(viewport: ["  three are prime.", "  say>>"]).summaries.isEmpty)
    }

    @Test func theEchoOfTheInstructionIsNotASummary() {
        // However the agent's input box wraps the instruction, no row is a bare marker.
        let words = WalkingMarker.outgoing("Run the tests").split(separator: " ").map(String.init)
        for width in 12...120 {
            var rows: [String] = []
            var row = ""
            for word in words {
                if !row.isEmpty, row.count + 1 + word.count > width {
                    rows.append("  " + row)
                    row = word
                } else {
                    row += (row.isEmpty ? "" : " ") + word
                }
            }
            rows.append("  " + row)
            #expect(WalkingScreen(viewport: rows).summaries.isEmpty, "width \(width)")
        }
    }

    @Test func markdownAndRepeatedSpacesAreNotSpoken() {
        #expect(WalkingScreen.spoken(["The **tests** pass;", "", "`main`   is _green_."]) == "The tests pass; main is green.")
    }

    @Test func aLongSummaryIsCutAtASentence() {
        let sentence = "This sentence has exactly forty characters. "
        let text = WalkingScreen.spoken([String(repeating: sentence, count: 30)])
        #expect(text.count <= WalkingScreen.maxSummaryCharacters)
        #expect(text.hasSuffix("characters."))
        let unbroken = WalkingScreen.spoken([String(repeating: "word ", count: 300)])
        #expect(unbroken.count <= WalkingScreen.maxSummaryCharacters + 2)
        #expect(unbroken.hasSuffix("word …"))
    }

    @Test(arguments: [
        "✻ Herding…", "✶ Unfurling… (4s · thinking)", "* Unfurling… (5s · thought for 3s)", "· Swirling…",
    ])
    func aSpinnerRowMeansWorking(row: String) {
        #expect(WalkingScreen(viewport: ["❯ do it", row, "────", "❯ "]).activity == .working)
    }

    @Test(arguments: [
        "✻ Brewed for 8s · done 10:58 AM", "● Working… on it", "  ⎿  Tip: Use git worktrees…", "A Word…", "- item…",
        "✻ herding…",
    ])
    func otherRowsDoNot(row: String) {
        #expect(WalkingScreen(viewport: [row, "────", "❯ "]).activity == .idle)
    }

    @Test func aPermissionQuestionWins() {
        let screen = WalkingScreen(viewport: [
            "✢ Swirling…", " Bash command", " touch probe-file.txt", " Do you want to proceed?", " ❯ 1. Yes", "   2. No",
        ])
        #expect(screen.activity == .askingPermission)
        // The question alone, quoted in a reply, is not one.
        #expect(WalkingScreen(viewport: ["● Do you want to proceed?", "  I would."]).activity == .idle)
    }

    // MARK: - The recording

    @Test func theRecordedTurnIsReadOnce() {
        var watcher = WalkingPaneWatcher()
        var events: [WalkingPaneWatcher.Event] = []
        var time = 0.0
        for (index, frame) in WalkingRecording.turnWithSummary.enumerated() {
            events += watcher.handle(viewport: frame, isInitial: index == 0, time: time)
            time += 0.2
        }
        events += watcher.tick(time: time + 5)
        #expect(events == [
            .summary(
                "Three primes above one hundred are 101, 103, and 107. Each is below 11 squared, so you only need "
                    + "to test 2, 3, 5, and 7. None of those four divides any of them, so all three are prime.")
        ])
        #expect(watcher.activity == .idle)
        #expect(watcher.deadline == nil)
    }

    @Test func theRecordedPermissionQuestionIsReportedOnceAndTheOldSummaryIsNotReadAgain() {
        var watcher = WalkingPaneWatcher()
        var events: [WalkingPaneWatcher.Event] = []
        var time = 0.0
        // The last frame is from after the question was dismissed with Escape.
        for (index, frame) in WalkingRecording.permissionQuestion.dropLast().enumerated() {
            events += watcher.handle(viewport: frame, isInitial: index == 0, time: time)
            time += 0.2
        }
        events += watcher.tick(time: time + 5)
        #expect(events == [.askingPermission])
        #expect(watcher.activity == .askingPermission)
    }

    // MARK: - The watcher

    private let idle = ["❯ "]
    private let working = ["✻ Herding…", "❯ "]

    @Test func whatIsOnScreenAtTheStartIsOld() {
        var watcher = WalkingPaneWatcher()
        #expect(watcher.handle(viewport: ["<<say", "Old news.", "say>>"], isInitial: true, time: 0).isEmpty)
        #expect(watcher.lastSummary == "Old news.")
        #expect(watcher.handle(viewport: ["<<say", "Old news.", "say>>", "❯ "], isInitial: false, time: 1).isEmpty)
        #expect(watcher.handle(viewport: ["<<say", "Old news.", "say>>", "<<say", "New.", "say>>"], isInitial: false, time: 2)
            == [.summary("New.")])
        #expect(watcher.lastSummary == "New.")
    }

    @Test func workThatEndsWithoutASummaryIsReportedAfterTheSettleTime() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(viewport: idle, isInitial: true, time: 0)
        #expect(watcher.handle(viewport: working, isInitial: false, time: 1).isEmpty)
        #expect(watcher.deadline == nil)
        #expect(watcher.handle(viewport: idle, isInitial: false, time: 2).isEmpty)
        #expect(watcher.deadline == 4)
        // Between two tool calls the spinner is gone for a moment.
        #expect(watcher.handle(viewport: working, isInitial: false, time: 2.5).isEmpty)
        #expect(watcher.deadline == nil)
        #expect(watcher.handle(viewport: idle, isInitial: false, time: 4).isEmpty)
        #expect(watcher.tick(time: 5.5).isEmpty)
        #expect(watcher.tick(time: 6) == [.finishedSilently])
        #expect(watcher.tick(time: 9).isEmpty)
        #expect(watcher.deadline == nil)
    }

    /// Claude Code shows no spinner while it writes out a long reply (recorded: six
    /// seconds without one, a frame every few tenths of a second).
    @Test func aReplyThatIsStillBeingWrittenIsNotTheEndOfTheWork() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(viewport: idle, isInitial: true, time: 0)
        _ = watcher.handle(viewport: working, isInitial: false, time: 1)
        var reply: [String] = []
        var time = 2.0
        for line in ["First.", "Second.", "Third.", "<<say", "Short."] {
            reply.append(line)
            #expect(watcher.handle(viewport: reply + idle, isInitial: false, time: time).isEmpty)
            // The same frame again does not count as a change.
            #expect(watcher.handle(viewport: reply + idle, isInitial: false, time: time + 0.5).isEmpty)
            time += 1.5
        }
        #expect(watcher.handle(viewport: reply + ["say>>"] + idle, isInitial: false, time: time) == [.summary("Short.")])
        #expect(watcher.tick(time: time + 10).isEmpty)
    }

    @Test func aSummaryOfAnEarlierTurnDoesNotStandInForTheNext() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(viewport: idle, isInitial: true, time: 0)
        _ = watcher.handle(viewport: working, isInitial: false, time: 1)
        #expect(watcher.handle(viewport: ["<<say", "One.", "say>>"] + idle, isInitial: false, time: 2) == [.summary("One.")])
        #expect(watcher.tick(time: 10).isEmpty)
        _ = watcher.handle(viewport: ["<<say", "One.", "say>>"] + working, isInitial: false, time: 11)
        _ = watcher.handle(viewport: ["<<say", "One.", "say>>"] + idle, isInitial: false, time: 12)
        #expect(watcher.tick(time: 14) == [.finishedSilently])
    }

    @Test func aPermissionQuestionIsReportedAgainAfterWorkWentOn() {
        let question = [" Do you want to proceed?", " ❯ 1. Yes"]
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(viewport: idle, isInitial: true, time: 0)
        #expect(watcher.handle(viewport: question, isInitial: false, time: 1) == [.askingPermission])
        #expect(watcher.handle(viewport: question, isInitial: false, time: 2).isEmpty)
        _ = watcher.handle(viewport: working, isInitial: false, time: 3)
        #expect(watcher.handle(viewport: question, isInitial: false, time: 4) == [.askingPermission])
    }
}

@Suite struct ZellijPanesTests {
    @Test func commandsQuoteEveryWord() {
        #expect(ZellijPaneCommands.list(session: "my work")
            == #"exec $SHELL -lc 'exec '\''zellij'\'' '\''--session'\'' '\''my work'\'' '\''action'\'' '\''list-panes'\'' '\''--all'\'' '\''--json'\'''"#)
        let paste = ZellijPaneCommands.paste(session: "s", pane: "terminal_3", text: "it's $(rm -rf ~); `x`\n\u{1B}[201~ done")
        // Nothing of the text is outside single quotes, and no control character is left.
        #expect(paste.contains(#"'\''it'\''\'\'''\''s $(rm -rf ~); `x`  [201~ done'\'''"#))
        #expect(!paste.unicodeScalars.contains { $0.properties.generalCategory == .control })
        let subscribe = ZellijPaneCommands.subscribe(session: "s", panes: ["terminal_1", "terminal_4"])
        #expect(subscribe.hasPrefix("exec $SHELL -lc 'exec sh -c "))
        #expect(subscribe.contains("subscribe") && subscribe.contains("terminal_1") && subscribe.contains("terminal_4"))
    }

    @Test func theListLeavesOutPluginsAndExitedPanes() {
        let json = """
            Welcome to the host!
            [{"id":0,"is_plugin":true,"title":"tab-bar","tab_name":"Tab #1"},
             {"id":0,"is_plugin":false,"is_focused":true,"exited":false,"title":"✳ Prime numbers above 100","terminal_command":null,"tab_name":"agents"},
             {"id":2,"is_plugin":false,"is_focused":false,"exited":false,"title":"alice@host:~","terminal_command":null,"tab_name":"agents"},
             {"id":3,"is_plugin":false,"exited":true,"title":"done","terminal_command":"make","tab_name":"build"},
             {"id":4,"is_plugin":false,"exited":false,"title":"x","terminal_command":"/usr/local/bin/codex --full-auto","tab_name":"build"}]
            """
        let listing = ZellijPaneCommands.parseList(stdout: Data(json.utf8), stderr: "", exitStatus: 0)
        guard case .panes(let panes) = listing else {
            Issue.record("\(listing)")
            return
        }
        #expect(panes.map(\.id) == ["terminal_0", "terminal_2", "terminal_4"])
        #expect(panes.map(\.looksLikeAgent) == [true, false, true])
        #expect(panes[0].tabName == "agents")
        #expect(panes[0].isFocused)
    }

    @Test func failuresOfTheList() {
        func parse(_ stderr: String, _ status: Int?) -> ZellijPaneListing {
            ZellijPaneCommands.parseList(stdout: Data(), stderr: stderr, exitStatus: status)
        }
        #expect(parse("bash: line 1: exec: zellij: not found", 127) == .zellijMissing)
        #expect(parse("error: unrecognized subcommand 'list-panes'", 2) == .zellijTooOld)
        #expect(parse("Session 'gone' not found. The following sessions are active:\nwork [Created 3s ago]", 0) == .noSuchSession)
        #expect(ZellijPaneCommands.parseList(
            stdout: Data("Session 'gone' not found. The following sessions are active:\n[x]".utf8), stderr: "", exitStatus: 0)
            == .noSuchSession)
        #expect(parse("", 1) == .failed("zellij list-panes failed (exit status 1)"))
        #expect(ZellijPaneCommands.parseList(stdout: Data("nonsense".utf8), stderr: "", exitStatus: 0)
            == .failed("zellij list-panes: unexpected output"))
    }

    @Test func eventsOfTheStream() {
        #expect(ZellijPaneEvent.parse(line: #"{"event":"pane_update","is_initial":true,"pane_id":"terminal_0","scrollback":null,"viewport":["a ","b"]}"#)
            == .update(pane: "terminal_0", viewport: ["a ", "b"], isInitial: true))
        #expect(ZellijPaneEvent.parse(line: #"{"event":"pane_closed","pane_id":"terminal_7"}"#) == .closed(pane: "terminal_7"))
        #expect(ZellijPaneEvent.parse(line: #"{"event":"something_new","pane_id":"terminal_7"}"#) == nil)
        #expect(ZellijPaneEvent.parse(line: "Welcome to the host!") == nil)
    }

    @Test func linesAreCutOnBytes() {
        var splitter = LineSplitter()
        let bytes = Array("grüße\r\nzwei\n\ndrei".utf8)
        var lines: [String] = []
        // Every chunking, also inside the two-byte letters.
        for chunk in bytes { lines += splitter.append(Data([chunk])) }
        #expect(lines == ["grüße", "zwei", ""])
        #expect(splitter.append(Data("\n".utf8)) == ["drei"])
    }

    @Test func anOverlongLineIsDroppedWhole() {
        var splitter = LineSplitter(maxLineBytes: 8)
        #expect(splitter.append(Data("ok\n0123456789".utf8)) == ["ok"])
        #expect(splitter.append(Data("abc\nnext\n12345678\n123456789\nz\n".utf8)) == ["next", "12345678", "z"])
    }
}
