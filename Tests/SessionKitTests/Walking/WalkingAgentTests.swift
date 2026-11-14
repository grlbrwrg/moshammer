import Testing

@testable import SessionKit

@Suite struct WalkingSpeechTests {
    @Test func codeBlocksAreLeftOutAndTheRestIsSaid() {
        let markdown = """
            ## What I did

            I changed **two files** and ran `swift test`:

            ```bash
            for f in *.txt; do echo "$f"; done
            ```

            All _green_ now. See [the run](https://example.com/run/1) or https://example.com/x.
            """
        #expect(WalkingSpeech.paragraphs(markdown: markdown) == [
            "What I did.",
            "I changed two files and ran swift test:",
            "All green now. See the run or a link.",
        ])
    }

    @Test func wrappedLinesAreOneParagraphAndListItemsAreTheirOwn() {
        let markdown = """
            The first line
            goes on here.
            - one thing
              that continues
            - [x] another_thing done
            1. first
            2) second
            > quoted
            ---
            """
        #expect(WalkingSpeech.paragraphs(markdown: markdown) == [
            "The first line goes on here.",
            "one thing that continues",
            "another_thing done",
            "1. first",
            "2) second quoted",
        ])
    }

    @Test func aTableIsSaidRowByRow() {
        let markdown = """
            | Pattern | Matches |
            |---------|---------|
            | `*.txt` | Text files |
            """
        #expect(WalkingSpeech.paragraphs(markdown: markdown) == ["Pattern, Matches.", ".txt, Text files."])
    }

    @Test func anUnclosedCodeBlockSwallowsTheRestAndOnlyCodeIsNothing() {
        #expect(WalkingSpeech.paragraphs(markdown: "Look:\n~~~\ncode\n```\nmore code").count == 1)
        #expect(WalkingSpeech.paragraphs(markdown: "```\ncode\n```\n").isEmpty)
        #expect(WalkingSpeech.paragraphs(markdown: "  \n***\n").isEmpty)
    }
}

@Suite struct WalkingPaneWatcherTests {
    @Test func whatIsSaidIsReportedByParagraphAndTheEndAfterTheSettleTime() {
        var watcher = WalkingPaneWatcher()
        #expect(watcher.handle(status: .idle, time: 0).isEmpty)
        #expect(watcher.handle(status: .busy, time: 1).isEmpty)
        #expect(watcher.activity == .working)
        #expect(watcher.handle(said: "One.\n\nTwo.", time: 2) == [.said("One."), .said("Two.")])
        #expect(watcher.deadline == nil)
        #expect(watcher.handle(status: .idle, time: 3).isEmpty)
        #expect(watcher.deadline == 4.5)
        // The last words arrive after the status.
        #expect(watcher.handle(said: "Three.", time: 3.5) == [.said("Three.")])
        #expect(watcher.tick(time: 4.9).isEmpty)
        #expect(watcher.tick(time: 5) == [.finished(spoke: true)])
        #expect(watcher.tick(time: 9).isEmpty)
        #expect(watcher.deadline == nil)
    }

    @Test func aTurnWithoutWordsEndsSilently() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(status: .idle, time: 0)
        _ = watcher.handle(status: .busy, time: 1)
        #expect(watcher.handle(said: "```\ncode\n```", time: 2).isEmpty)
        #expect(watcher.handle(status: .idle, time: 3).isEmpty)
        #expect(watcher.tick(time: 4.5) == [.finished(spoke: false)])
    }

    @Test func workGoingOnCancelsTheEnd() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(status: .idle, time: 0)
        _ = watcher.handle(status: .busy, time: 1)
        _ = watcher.handle(status: .idle, time: 2)
        #expect(watcher.handle(status: .busy, time: 2.5).isEmpty)
        #expect(watcher.tick(time: 10).isEmpty)
    }

    @Test func aTurnTooShortToShowBusyStillEnds() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(status: .idle, time: 0)
        #expect(watcher.handle(said: "Yes.", time: 5) == [.said("Yes.")])
        #expect(watcher.tick(time: 6.5) == [.finished(spoke: true)])
    }

    @Test func aQuestionIsReportedOncePerQuestion() {
        var watcher = WalkingPaneWatcher()
        _ = watcher.handle(status: .busy, time: 0)
        #expect(watcher.handle(status: .waiting, time: 1) == [.waiting])
        #expect(watcher.activity == .askingPermission)
        #expect(watcher.handle(status: .waiting, time: 2).isEmpty)
        #expect(watcher.handle(status: .busy, time: 3).isEmpty)
        #expect(watcher.handle(status: .waiting, time: 4) == [.waiting])
        #expect(watcher.tick(time: 60).isEmpty)
    }

    @Test func howTheAgentIsFoundAtTheStartIsNotNews() {
        var watcher = WalkingPaneWatcher()
        #expect(watcher.handle(status: .waiting, time: 0).isEmpty)
        #expect(watcher.handle(status: .idle, time: 1).isEmpty)
        #expect(watcher.tick(time: 2.5) == [.finished(spoke: false)])
        watcher.restart()
        #expect(watcher.handle(status: .busy, time: 3).isEmpty)
        #expect(watcher.handle(status: .idle, time: 4).isEmpty)
        #expect(watcher.tick(time: 5.5) == [.finished(spoke: false)])
    }
}

@Suite struct WalkingLogTests {
    @Test func linesAreStampedFromTheFirstAndTheOldestAreDropped() {
        var log = WalkingLog()
        #expect(log.isEmpty)
        log.add("start", time: 100)
        log.add("heard “hello”", time: 101.256)
        #expect(log.text == "   0.00  start\n   1.26  heard “hello”")
        for n in 0..<WalkingLog.maxLines { log.add("line \(n)", time: 102) }
        #expect(log.lines.count == WalkingLog.maxLines)
        #expect(log.text.hasPrefix("(2 older lines dropped)\n   2.00  line 0\n"))
    }
}
