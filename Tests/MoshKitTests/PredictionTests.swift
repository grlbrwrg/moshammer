import Foundation
import Testing

@testable import MoshKit

/// A client, a scripted server with real screens, and a user who types: the pieces of a
/// keystroke's life are stepped by hand (the key, its echo, the echo acknowledgement).
struct Typist {
    var pair: Pair
    var host = ScreenServer()
    /// The round trip the client measures from the server's frames.
    var rtt: UInt64
    private var typedCount = 0

    init(
        mode: MoshPrediction = .adaptive, rtt: UInt64 = 70, prompt: String = "$ ",
        configure: (inout MoshCore.Config) -> Void = { _ in }
    ) throws {
        var config = MoshCore.Config.forTests
        config.prediction = mode
        configure(&config)
        self.pair = try Pair(config: config)
        self.pair.connect()
        self.rtt = rtt
        self.host.produce(prompt)
        self.send()
    }

    /// The server sends a state (the newest by default), built on `base` (by default what
    /// the client shows). It acknowledges every input state it has.
    mutating func send(from base: UInt64? = nil, to state: UInt64? = nil, echoAck: Bool = false) {
        var instruction = self.host.instruction(
            from: base ?? self.pair.client.hostState, to: state, echoAck: echoAck ? self.pair.server.newestInput : nil)
        instruction.ackNumber = self.pair.server.newestInput
        self.pair.deliver(
            self.pair.server.datagrams(
                for: instruction, timestamp: 0, timestampReply: UInt16(truncatingIfNeeded: self.pair.now &- self.rtt)))
    }

    mutating func key(_ text: String) { self.key(Array(text.utf8)) }

    mutating func key(_ bytes: [UInt8], predict: Bool = true) {
        self.pair.client.userInput(bytes, now: self.pair.now, predict: predict)
        self.pair.outbox += self.pair.drain()
        self.typedCount += bytes.count
        self.pair.run(for: 2)
    }

    /// Lets time pass until the server has every key.
    mutating func arrive(sourceLocation: SourceLocation = #_sourceLocation) {
        var waited = 0
        while self.pair.server.typed.count < self.typedCount, waited < 5000 {
            self.pair.run(for: 1)
            waited += 1
        }
        #expect(self.pair.server.typed.count == self.typedCount, "the keys did not arrive", sourceLocation: sourceLocation)
    }

    /// The remote program printed `output`: a frame without an echo acknowledgement.
    mutating func remote(_ output: String) {
        self.arrive()
        self.host.produce(output)
        self.send()
    }

    /// The echo acknowledgement for everything typed so far, as a frame of its own.
    mutating func acknowledge() {
        self.arrive()
        self.host.produce("")
        self.send(echoAck: true)
    }

    /// A key, its echo and the acknowledgement.
    mutating func confirm(_ text: String) {
        self.key(text)
        self.remote(text)
        self.acknowledge()
    }

    /// What a terminal that got every byte so far shows.
    var shown: HostScreen { self.pair.display(cols: self.host.screens[self.host.newest]!.cols, rows: self.host.screens[self.host.newest]!.rows) }
    var line: String { self.shown.text[self.shown.cursorY] }
    var confirmed: HostScreen { self.host.screens[self.pair.client.hostState]! }
    var statistics: PredictiveEcho.Statistics { self.pair.client.statistics.prediction }

    /// The terminal shows what the client believes it shows, and no repaint was needed.
    func check(sourceLocation: SourceLocation = #_sourceLocation) {
        if let displayed = self.pair.client.displayedScreen {
            #expect(self.shown.shows(displayed), "the terminal is not where the client thinks", sourceLocation: sourceLocation)
        }
        #expect(self.pair.client.statistics.hostDiffsRepainted == 0, sourceLocation: sourceLocation)
        #expect(self.pair.client.confirmedScreen?.canonical == self.confirmed.canonical, sourceLocation: sourceLocation)
    }

    /// Everything is acknowledged: the terminal shows the server's screen, exactly.
    func settled(sourceLocation: SourceLocation = #_sourceLocation) {
        self.check(sourceLocation: sourceLocation)
        #expect(self.shown.canonical == self.confirmed.canonical, sourceLocation: sourceLocation)
        #expect(self.pair.client.displayedScreen == self.pair.client.confirmedScreen, sourceLocation: sourceLocation)
    }
}

/// Local echo prediction in the state machine (ADR 0020).
@Suite struct PredictionTests {
    // MARK: Typing at a prompt

    @Test func typedCharactersAreShownAtOnceOnceTheEpochIsConfirmed() throws {
        var t = try Typist()
        t.key("l")
        // Nothing of this epoch was confirmed yet: not shown.
        #expect(t.line == "$")
        #expect(t.statistics.guessesMade == 1)
        t.remote("l")
        #expect(t.line == "$ l")
        t.acknowledge()
        #expect(t.statistics.guessesConfirmed == 1)
        t.settled()

        // From here on every key is on screen before the server has even seen it.
        t.key("s")
        #expect(t.line == "$ ls")
        #expect(t.shown.cursorX == 4)
        #expect(t.pair.client.confirmedScreen?.text[0] == "$ l")
        t.key(" ")
        t.key("-")
        t.key("a")
        #expect(t.line == "$ ls -a")
        #expect(t.shown.cursorX == 7)
        t.check()
        // The echo arrives before its acknowledgement: nothing moves.
        t.remote("s -a")
        #expect(t.line == "$ ls -a")
        #expect(t.shown.cursorX == 7)
        t.check()
        t.acknowledge()
        #expect(t.statistics.guessesShown == 4)
        #expect(t.statistics.guessesConfirmed == 5)
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.statistics.glitches == 0)
        t.settled()
    }

    /// The server's echo of the first keys arrives while later ones are still guesses, and
    /// the acknowledgement names fewer keys than the screen already shows.
    @Test func anAcknowledgementThatLagsBehindTheScreenConfirmsWhatItCovers() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        t.arrive()
        let afterB = t.pair.server.newestInput
        t.key("c")
        t.key("d")
        // The screen shows b and c; the acknowledgement covers b only.
        t.arrive()
        t.host.produce("bc")
        var instruction = t.host.instruction(from: t.pair.client.hostState, echoAck: afterB)
        instruction.ackNumber = t.pair.server.newestInput
        t.pair.deliver(instruction)
        #expect(t.line == "$ abcd")
        #expect(t.shown.cursorX == 6)
        #expect(t.statistics.guessesConfirmed == 2)
        #expect(t.statistics.guessesWrong == 0)
        t.check()
        t.remote("d")
        t.acknowledge()
        #expect(t.statistics.guessesConfirmed == 4)
        t.settled()
    }

    @Test func onAFastLinkNothingIsShownAndTheBytesAreTheServers() throws {
        var fast = try Typist(rtt: 12)
        var off = try Typist(mode: .never, rtt: 12)
        for text in ["e", "c", "h", "o"] {
            fast.confirm(text)
            off.confirm(text)
        }
        let before = fast.pair.hostBytes
        fast.key("x")
        off.key("x")
        #expect(fast.pair.hostBytes == before)
        fast.remote("x")
        off.remote("x")
        fast.acknowledge()
        off.acknowledge()
        // Not one byte differs from a client without prediction.
        #expect(fast.pair.hostBytes == off.pair.hostBytes)
        #expect(fast.statistics.guessesShown == 0)
        #expect(fast.statistics.guessesConfirmed == 5)
        #expect(fast.pair.client.statistics.predictionUpdates == 0)
        #expect(off.statistics.guessesMade == 0)
    }

    @Test func showingFollowsTheRoundTripWithHysteresis() throws {
        var t = try Typist(rtt: 30)
        t.confirm("a")
        // 30 ms: between the thresholds, and it was not showing.
        t.key("b")
        #expect(t.line == "$ a")
        t.remote("b")
        t.acknowledge()
        // The link gets slow.
        t.rtt = 60
        for _ in 0..<30 { t.acknowledge() }
        #expect((t.pair.client.rtt.srtt ?? 0) > 35)
        t.key("c")
        #expect(t.line == "$ abc")
        t.remote("c")
        t.acknowledge()
        // Back to 30 ms: it keeps showing.
        t.rtt = 30
        for _ in 0..<40 { t.acknowledge() }
        #expect((t.pair.client.rtt.srtt ?? 0) < 35)
        #expect((t.pair.client.rtt.srtt ?? 0) > 25)
        t.key("d")
        #expect(t.line == "$ abcd")
        t.remote("d")
        t.acknowledge()
        // Fast: off again.
        t.rtt = 10
        for _ in 0..<40 { t.acknowledge() }
        #expect((t.pair.client.rtt.srtt ?? 100) < 25)
        t.key("e")
        #expect(t.line == "$ abcd")
        t.remote("e")
        t.acknowledge()
        t.settled()
    }

    @Test func alwaysShowsOnAFastLinkAndNeverGuessesNothing() throws {
        var always = try Typist(mode: .always, rtt: 5)
        always.confirm("a")
        always.key("b")
        #expect(always.line == "$ ab")
        always.remote("b")
        always.acknowledge()
        always.settled()

        var never = try Typist(mode: .never, rtt: 300)
        never.confirm("a")
        never.key("b")
        #expect(never.line == "$ a")
        #expect(never.statistics.guessesMade == 0)
    }

    @Test func unconfirmedGuessesAreUnderlinedOnAVerySlowLink() throws {
        var t = try Typist(rtt: 160)
        t.confirm("a")
        t.key("b")
        let guessed = t.shown.lines[0].cells[3]
        #expect(guessed.scalar == UInt32(UInt8(ascii: "b")))
        #expect(guessed.style.attributes & HostScreen.Style.underline != 0)
        t.remote("b")
        // The server's own cell is shown as the server painted it.
        #expect(t.shown.lines[0].cells[3].style.attributes & HostScreen.Style.underline == 0)
        t.acknowledge()
        t.settled()

        var slow = try Typist(rtt: 70)
        slow.confirm("a")
        slow.key("b")
        #expect(slow.shown.lines[0].cells[3].scalar == UInt32(UInt8(ascii: "b")))
        #expect(slow.shown.lines[0].cells[3].style.attributes & HostScreen.Style.underline == 0)
    }

    @Test func aGuessTakesTheBackgroundOfTheCellItIsTypedInto() throws {
        var t = try Typist(prompt: "\u{1b}[0;1;32;44m$\u{1b}[0;44m \u{1b}[K")
        t.confirm("a")
        t.key("b")
        let guessed = t.shown.lines[0].cells[3]
        #expect(guessed.style.background == HostScreen.Style.palette(4))
        #expect(guessed.style.foreground == 0)
        #expect(guessed.style.attributes == 0)
        t.check()
    }

    // MARK: Editing

    @Test func backspaceAtTheEndOfTheLine() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        t.key("c")
        #expect(t.line == "$ abc")
        t.key([0x7f])
        #expect(t.line == "$ ab")
        #expect(t.shown.cursorX == 4)
        t.key([0x7f])
        t.key("x")
        #expect(t.line == "$ ax")
        #expect(t.shown.cursorX == 4)
        t.check()
        // All of it in one frame: the screen holds the net effect.
        t.remote("x")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.statistics.guessesConfirmed == 6)
        t.settled()
    }

    @Test func backspaceIsNotGuessedAtTheStartOfARow() throws {
        var t = try Typist(prompt: "")
        t.key([0x7f])
        #expect(t.statistics.guessesMade == 0)
    }

    @Test func wideCharactersTakeTwoCells() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("漢")
        t.key("字")
        #expect(t.line == "$ a漢字")
        #expect(t.shown.cursorX == 7)
        #expect(t.shown.lines[0].cells[3].kind == HostScreen.Cell.wideHead)
        #expect(t.shown.lines[0].cells[4].kind == HostScreen.Cell.wideTail)
        t.check()
        t.key([0x7f])
        #expect(t.line == "$ a漢")
        #expect(t.shown.cursorX == 5)
        t.check()
        t.remote("漢")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        t.settled()
    }

    @Test func combiningMarksAndFlagsAreNotGuessed() throws {
        var t = try Typist()
        t.confirm("e")
        t.key("\u{301}")
        t.key("🇩")
        #expect(t.statistics.guessesMade == 1)
        #expect(t.line == "$ e")
    }

    @Test func cursorLeftAndRightOverText() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        t.key("c")
        t.key("\u{1b}[D")
        t.key("\u{1b}OD")
        #expect(t.shown.cursorX == 3)
        #expect(t.line == "$ abc")
        t.key("\u{1b}[C")
        #expect(t.shown.cursorX == 4)
        t.check()
        t.remote("bc\u{8}")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.statistics.guessesMade == 6)
        t.settled()
        // Right at the end of the text, left into the blank before it: not guessed.
        t.key("\u{1b}[C")
        t.key("\u{1b}[C")
        #expect(t.statistics.guessesMade == 7)
    }

    @Test func typingInsideTextMovesTheRestOfIt() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("c")
        t.key("d")
        t.key("\u{1b}[D")
        t.key("\u{1b}[D")
        t.key("b")
        #expect(t.line == "$ abcd")
        #expect(t.shown.cursorX == 4)
        t.key([0x7f])
        #expect(t.line == "$ acd")
        #expect(t.shown.cursorX == 3)
        t.key("X")
        #expect(t.line == "$ aXcd")
        t.check()
        // What a shell prints for that.
        t.remote("cd\u{8}\u{8}bcd\u{8}\u{8}\u{8}cd \u{8}\u{8}\u{8}Xcd\u{8}\u{8}")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        t.settled()
    }

    /// A program that overwrites instead of inserting: the guess for the rest of the line
    /// was wrong, and is seen to be.
    @Test func aProgramThatOverwritesRefutesTheMovedText() throws {
        var t = try Typist()
        t.confirm("a")
        t.confirm("b")
        t.confirm("c")
        t.remote("\u{8}\u{8}")
        t.key("X")
        #expect(t.line == "$ aXbc")
        t.remote("X")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 1)
        #expect(t.line == "$ aXc")
        t.settled()
    }

    // MARK: The right margin

    @Test func nothingIsGuessedIntoTheLastColumn() throws {
        var t = try Typist(prompt: String(repeating: "p", count: 75) + "> ")
        t.confirm("a")
        #expect(t.shown.cursorX == 78)
        // Column 79 (of 80) may be typed into: the cursor then stands on the last column.
        t.key("b")
        #expect(t.shown.cursorX == 79)
        #expect(t.statistics.guessesMade == 2)
        // The last column itself, and what follows on the next row: the program's business.
        t.key("c")
        t.key("d")
        #expect(t.shown.cursorX == 79)
        #expect(t.shown.cursorY == 0)
        #expect(t.shown.text[1] == "")
        t.check()
        t.remote("bcd")
        t.acknowledge()
        #expect(t.shown.text[1] == "d")
        // The frame also shows what the keys after it did: no verdict on the guess.
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.statistics.glitches == 0)
        t.settled()
    }

    @Test func aWideCharacterThatDoesNotFitIsNotGuessed() throws {
        var t = try Typist(prompt: String(repeating: "p", count: 75) + "> ")
        t.confirm("a")
        t.key("漢")
        #expect(t.statistics.guessesMade == 1)
        #expect(t.shown.cursorX == 78)
    }

    /// The border of a pane (Zellij): text is not typed over it.
    @Test func nothingIsGuessedOntoABorder() throws {
        var t = try Typist(prompt: "\u{1b}[1;8H│\u{1b}[1;1H$ ")
        t.confirm("a")
        t.key("b")
        t.key("c")
        t.key("d")
        #expect(t.line == "$ abcd │")
        // The next one would leave the cursor on the border.
        t.key("e")
        #expect(t.line == "$ abcd │")
        #expect(t.statistics.guessesMade == 4)
        t.check()
    }

    // MARK: Wrong guesses

    @Test func whatAPasswordPromptTakesIsNeverShown() throws {
        var t = try Typist(prompt: "Password: ")
        let before = t.pair.hostBytes
        for character in "hunter2" {
            t.key(String(character))
            t.acknowledge()
        }
        #expect(t.pair.hostBytes == before)
        #expect(t.statistics.guessesMade == 7)
        #expect(t.statistics.guessesShown == 0)
        #expect(t.statistics.guessesWrong == 7)
        #expect(t.statistics.glitches == 0)
        t.settled()
    }

    /// `sudo` after a confirmed command line: Enter starts a new epoch, so the password is
    /// not shown although typing was being shown a moment ago.
    @Test func afterEnterNothingIsShownUntilTheServerConfirmsAgain() throws {
        var t = try Typist()
        t.confirm("l")
        t.key("s")
        #expect(t.line == "$ ls")
        t.key("\r")
        t.key("p")
        t.key("w")
        // The guesses for p and w exist, but nobody sees them.
        #expect(t.line == "$ ls")
        #expect(t.statistics.guessesMade == 4)
        t.remote("s\r\nPassword: ")
        t.acknowledge()
        #expect(t.line == "Password:")
        #expect(t.statistics.guessesShown == 1)
        #expect(t.statistics.glitches == 0)
        t.settled()
        // The next prompt: one confirmed character, then it shows again.
        t.key("\r")
        t.remote("\r\n$ ")
        t.acknowledge()
        t.key("c")
        #expect(t.line == "$")
        t.remote("c")
        t.acknowledge()
        t.key("d")
        #expect(t.line == "$ cd")
        t.remote("d")
        t.acknowledge()
        t.settled()
    }

    /// The acknowledgement for the last characters of a line arrives in a frame that
    /// already shows what Enter did: no verdict on them, and no penalty.
    @Test func guessesBeforeAKeyThatChangedTheScreenAreNotCountedAsWrong() throws {
        var t = try Typist()
        t.confirm("l")
        t.key("s")
        t.key("\r")
        t.remote("s\r\nfile\r\n$ ")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.statistics.glitches == 0)
        t.settled()
    }

    @Test func aWrongGuessIsWithdrawnAndTheNextEpochsNeedMoreProof() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("j")
        #expect(t.line == "$ aj")
        // The program did something else with the key.
        t.remote("\u{1b}[2;1Hmoved\u{1b}[1;4H")
        #expect(t.line == "$ aj")
        t.acknowledge()
        #expect(t.line == "$ a")
        #expect(t.statistics.glitches == 1)
        #expect(t.statistics.guessesWrong == 1)
        t.settled()

        // Cautious now: one confirmed character is not enough, three are.
        t.confirm("b")
        t.key("c")
        #expect(t.line == "$ ab")
        t.remote("c")
        t.acknowledge()
        t.confirm("d")
        t.key("e")
        #expect(t.line == "$ abcde")
        t.remote("e")
        t.acknowledge()
        t.settled()

        // Later, one is enough again.
        t.key("\r")
        t.remote("\r\n$ \u{1b}[K")
        t.acknowledge()
        t.pair.run(for: 5000)
        t.confirm("x")
        t.key("y")
        #expect(t.line == "$ xy")
        t.check()
    }

    /// Movement alone proves nothing: in an editor's command mode the cursor moves as
    /// guessed, and the next letter is a command.
    @Test func cursorMovementAndBlanksDoNotConfirmAnEpoch() throws {
        var t = try Typist(prompt: "text here\u{1b}[1;6H")
        t.key("\u{1b}[C")
        t.remote("\u{1b}[1;7H")
        t.acknowledge()
        #expect(t.statistics.guessesConfirmed == 1)
        t.key("j")
        #expect(t.line == "text here")
        #expect(t.statistics.guessesShown == 0)
    }

    @Test func aGuessWithoutAVerdictIsWithdrawnOnceTheServerHasTheKey() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        // The server acknowledges the input state, but no echo acknowledgement follows.
        t.arrive()
        t.send()
        t.pair.run(for: 400)
        #expect(t.line == "$ ab")
        t.pair.run(for: 1200)
        #expect(t.line == "$ a")
        #expect(t.statistics.glitches == 1)
        t.settled()
    }

    /// An outage: the keys are on their way (the client retransmits), nothing says the
    /// guesses are wrong. They stay, underlined.
    @Test func guessesStayThroughAnOutageAndGetUnderlined() throws {
        var t = try Typist(rtt: 70)
        t.confirm("a")
        t.key("b")
        #expect(t.shown.lines[0].cells[3].style.attributes & HostScreen.Style.underline == 0)
        // The server hears nothing and says nothing.
        for _ in 0..<4000 {
            t.pair.now += 1
            t.pair.client.tick(now: t.pair.now)
            t.pair.drain()
        }
        #expect(t.line == "$ ab")
        #expect(t.shown.lines[0].cells[3].style.attributes & HostScreen.Style.underline != 0)
        t.check()
        t.pair.outbox = []
        t.remote("b")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        t.settled()
    }

    /// On a link that was fast, a guess that waits shows it to be slow right now.
    @Test func aGuessThatWaitsIsShownOnAFastLinkToo() throws {
        var t = try Typist(rtt: 10)
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ a")
        for _ in 0..<300 {
            t.pair.now += 1
            #expect((t.pair.client.nextWakeup(now: t.pair.now) ?? .max) <= t.pair.now + 3000)
            t.pair.client.tick(now: t.pair.now)
            t.pair.drain()
        }
        #expect(t.line == "$ ab")
        t.pair.outbox = []
        t.remote("b")
        t.acknowledge()
        t.settled()
        // And off again once the link answers quickly.
        t.key("c")
        #expect(t.line == "$ ab")
    }

    /// The core asks to be woken for its deadlines, and a deadline that passed does not
    /// make it ask again and again.
    @Test func deadlinesAreAskedForOnce() throws {
        var t = try Typist(rtt: 10)
        t.confirm("a")
        let typedAt = t.pair.now
        t.key("b")
        // The server has the key (nothing to retransmit), its verdict is awaited.
        t.arrive()
        t.send()
        t.pair.run(for: 1)
        // Driven like the session does it: sleep until the core wants to run.
        var wakeups = 0
        var shownAt: UInt64?
        var underlinedAt: UInt64?
        while t.pair.now < typedAt + 2500 {
            let next = try #require(t.pair.client.nextWakeup(now: t.pair.now))
            if wakeups > 0 { #expect(next > t.pair.now, "asked to run again at once") }
            t.pair.now = max(next, t.pair.now + 1)
            t.pair.client.tick(now: t.pair.now)
            t.pair.drain()
            wakeups += 1
            let cell = t.shown.lines[0].cells[3]
            if shownAt == nil, cell.scalar != 0 { shownAt = t.pair.now }
            if underlinedAt == nil, cell.style.attributes & HostScreen.Style.underline != 0 { underlinedAt = t.pair.now }
        }
        // Shown after 250 ms of waiting, underlined after 500 ms, withdrawn when no
        // verdict came (500 ms and two retransmission timeouts after the server had it).
        #expect(shownAt == typedAt + 250)
        #expect(underlinedAt == typedAt + 500)
        #expect(t.line == "$ a")
        #expect(t.statistics.glitches == 1)
        #expect(wakeups < 40)
    }

    // MARK: Context

    @Test func aHiddenCursorNeedsItsOwnConfirmation() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.remote("b")
        t.acknowledge()
        // A full-screen program takes over and turns the cursor off.
        t.remote("\u{1b}[?25l\u{1b}[H\u{1b}[2J> ")
        t.key("j")
        #expect(t.shown.text[0] == ">")
        t.acknowledge()
        #expect(t.statistics.glitches == 0)
        // It echoes after all (an input field it draws itself): confirmed there, shown there.
        t.confirm("x")
        t.key("y")
        #expect(t.shown.text[0] == "> xy")
        #expect(!t.shown.mode(25))
        t.check()
    }

    /// Every row has to prove itself anew (`mosh(1)`): the host moved the cursor to
    /// another row without a key of ours.
    @Test func anotherRowNeedsItsOwnConfirmation() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.remote("b")
        t.acknowledge()
        t.remote("\r\n> ")
        t.key("c")
        #expect(t.line == ">")
        t.remote("c")
        t.acknowledge()
        t.key("d")
        #expect(t.line == "> cd")
        #expect(t.statistics.guessesWrong == 0)
        t.check()
    }

    @Test func controlKeysEscapeAndPastesAreNotGuessed() throws {
        var t = try Typist()
        t.confirm("a")
        for bytes in [[0x09], [0x03], [0x1b], Array("\u{1b}[A".utf8), Array("\u{1b}[200~pasted\u{1b}[201~".utf8)] as [[UInt8]] {
            t.key(bytes)
        }
        t.key(String(repeating: "x", count: 65))
        #expect(t.statistics.guessesMade == 1)
        #expect(t.line == "$ a")
        // Each of them started a new epoch: the next character is not shown.
        t.key("b")
        #expect(t.line == "$ a")
    }

    @Test func aPhraseInOneWriteIsGuessedCharacterByCharacter() throws {
        var t = try Typist()
        t.confirm("a")
        t.key(" git status")
        #expect(t.line == "$ a git status")
        #expect(t.statistics.guessesMade == 12)
        t.remote(" git status")
        t.acknowledge()
        t.settled()
    }

    // MARK: The receiver with guesses on screen

    /// Frames built on states the terminal has left, a lost one, a duplicate, one out of
    /// order: the guesses stay on top, and the end is the server's screen.
    @Test func framesOnOlderStatesAreUsedUnderTheGuesses() throws {
        var t = try Typist()
        t.confirm("a")
        let base = t.pair.client.hostState
        t.key("b")
        t.key("c")
        t.arrive()
        // Output elsewhere on the screen, in three states; the second is lost.
        t.host.produce("\u{1b}[5;1Hone\u{1b}[1;4H")
        let one = t.host.newest
        t.send(from: base)
        t.host.produce("\u{1b}[6;1Htwo\u{1b}[1;4H")
        t.host.produce("\u{1b}[7;1Hthree\u{1b}[1;4Hb")
        t.send(from: base)
        #expect(t.pair.client.statistics.hostDiffsRebased >= 1)
        #expect(t.line == "$ abc")
        #expect(t.shown.text[6] == "three")
        t.check()
        // A late copy of an older state, and a duplicate.
        t.send(from: base, to: one)
        t.send(from: base)
        #expect(t.line == "$ abc")
        t.check()
        t.remote("c")
        t.acknowledge()
        #expect(t.statistics.guessesWrong == 0)
        #expect(t.pair.client.statistics.hostDiffsWithUnknownBase == 0)
        t.settled()
    }

    /// The server's bytes never reach a terminal that shows guesses: the guesses come
    /// off first, and the bytes that follow are the server's own.
    @Test func theServersBytesFollowTheWithdrawalOfTheGuesses() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        let before = t.pair.hostBytes.count
        t.remote("b\u{1b}[3;1Houtput\u{1b}[1;5H")
        let fed = Array(t.pair.hostBytes[before...])
        let servers = HostScreenDiff.bytes(from: t.host.screens[t.host.newest - 1]!, to: t.host.screens[t.host.newest]!)
        let position = fed.indices.first { fed[$0...].starts(with: servers) }
        #expect(position != nil && position != 0)
        t.check()
    }

    @Test func aSizeChangeDropsTheGuesses() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.pair.client.resize(cols: 100, rows: 30, now: t.pair.now)
        t.pair.outbox += t.pair.drain()
        // Taken back at once, in the old size; nothing is guessed until the repaint.
        #expect(t.pair.display().text[0] == "$ a")
        t.key("c")
        #expect(t.pair.display().text[0] == "$ a")
        #expect(t.statistics.guessesMade == 2)
        t.arrive()
        let shownBefore = t.pair.hostBytes.count
        t.host.resize(cols: 100, rows: 30, text: "\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J$ abc")
        t.send(echoAck: true)
        var display = HostScreen(cols: 100, rows: 30)
        display.feed(Array(t.pair.hostBytes[shownBefore...]))
        #expect(display.canonical == t.confirmed.canonical)
        #expect(t.pair.client.displayedScreen == t.pair.client.confirmedScreen)
        // In the new size it works as before.
        let confirmedBytes = t.pair.hostBytes.count
        t.confirm("d")
        t.key("e")
        display.feed(Array(t.pair.hostBytes[confirmedBytes...]))
        #expect(display.text[0] == "$ abcde")
        #expect(t.pair.client.statistics.hostDiffsRepainted == 0)
    }

    /// A repaint for a new size that arrives while guesses are shown (the size change was
    /// made elsewhere, or its repaint was slow).
    @Test func aRepaintReplacesTheGuesses() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        t.pair.client.resize(cols: 90, rows: 20, now: t.pair.now)
        t.key("c")
        t.arrive()
        let before = t.pair.hostBytes.count
        t.host.resize(cols: 90, rows: 20, text: "\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J$ abc")
        t.send(echoAck: true)
        var display = HostScreen(cols: 90, rows: 20)
        display.feed(Array(t.pair.hostBytes[before...]))
        #expect(display.text[0] == "$ abc")
        #expect(t.pair.client.displayedScreen == t.pair.client.confirmedScreen)
    }

    @Test func theModelSwitchingOffTakesTheGuessesAway() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.arrive()
        let before = t.pair.hostBytes.count
        let state = t.pair.client.hostState
        var odd = TransportInstruction()
        odd.oldNumber = state
        odd.newNumber = state + 1
        odd.throwawayNumber = state
        odd.ackNumber = t.pair.server.newestInput
        odd.diff = HostMessage(operations: [.hostBytes(Array("\u{1b}[2Lb".utf8))]).encoded()
        t.pair.deliver(odd)
        #expect(t.pair.client.confirmedScreen == nil)
        // First the guess comes off (the terminal shows the diff's base), then the
        // server's bytes as they are.
        let fed = Array(t.pair.hostBytes[before...])
        #expect(fed.suffix(5) == Array("\u{1b}[2Lb".utf8))
        var display = HostScreen(cols: 80, rows: 24)
        display.feed(Array(t.pair.hostBytes[..<(t.pair.hostBytes.count - 5)]))
        #expect(display.canonical == t.host.screens[state]!.canonical)
        // Without the model nothing is guessed.
        let made = t.statistics.guessesMade
        let bytes = t.pair.hostBytes
        t.key("c")
        t.pair.run(for: 2000)
        #expect(t.pair.hostBytes == bytes)
        #expect(t.statistics.guessesMade == made)
        #expect(t.pair.client.displayedScreen == nil)
    }

    @Test func turningPredictionOffInARunningSessionTakesTheGuessesBack() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.pair.client.setPrediction(.never, now: t.pair.now)
        t.pair.outbox += t.pair.drain()
        #expect(t.line == "$ a")
        t.key("c")
        #expect(t.line == "$ a")
        t.remote("bc")
        t.acknowledge()
        t.settled()
        // And on again: a new epoch.
        t.pair.client.setPrediction(.always, now: t.pair.now)
        t.key("d")
        #expect(t.line == "$ abc")
        t.remote("d")
        t.acknowledge()
        t.key("e")
        #expect(t.line == "$ abcde")
        t.check()
    }

    /// While the consumer of the output is far behind, the session asks for no guesses:
    /// they would only add to what waits for it.
    @Test func keysTypedWhileTheTerminalIsNotReadingAreNotGuessed() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.key(Array("c".utf8), predict: false)
        #expect(t.line == "$ a")
        #expect(t.statistics.guessesMade == 2)
        let bytes = t.pair.hostBytes.count
        t.key(Array("d".utf8), predict: false)
        #expect(t.pair.hostBytes.count == bytes)
        t.remote("bcd")
        t.acknowledge()
        t.settled()
    }

    @Test func closingTakesTheGuessesBack() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        #expect(t.line == "$ ab")
        t.pair.client.beginShutdown(now: t.pair.now)
        t.pair.drain()
        #expect(t.line == "$ a")
    }

    /// A process that resumes a session has no screen and no known input state: nothing
    /// is guessed until both are there, and then it works as in a new session.
    @Test func aResumedSessionGuessesOnlyOnceItHasAScreen() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("old process".utf8))
        pair.deliver(pair.server.frame())
        pair.run(for: 30)
        let snapshot = pair.client.snapshot(
            host: "192.0.2.1", port: 60001, key: ScriptedServer.key, createdAt: Date(timeIntervalSince1970: 0))
        var config = MoshCore.Config.forTests
        config.prediction = .always
        var client = try MoshCore(
            resuming: snapshot, cols: 80, rows: 24, config: config, wallClockMilliseconds: 1_700_000_000_000, now: 0,
            random: SeededGenerator(seed: 3))
        var server = pair.server
        var shown: [UInt8] = []
        client.userInput(Array("ab".utf8), now: 1)
        var output = client.drain()
        #expect(client.statistics.prediction.guessesMade == 0)
        for datagram in output.datagrams { server.receive(datagram) }
        for datagram in server.frame() { client.receive(datagram, now: 30) }
        output = client.drain()
        shown += output.hostBytes
        for datagram in output.datagrams { server.receive(datagram) }
        for datagram in server.frame() { client.receive(datagram, now: 60) }
        output = client.drain()
        shown += output.hostBytes
        #expect(client.confirmedScreen?.rows == 24)
        #expect(client.statistics.prediction.guessesMade == 0)
        #expect(client.displayedScreen == client.confirmedScreen)
        // Now it has a screen: keys are guessed (and shown once one was confirmed).
        client.userInput(Array("c".utf8), now: 70)
        #expect(client.statistics.prediction.guessesMade == 1)
    }

    @Test func aPauseDoesNotWithdrawGuessesThatWaited() throws {
        var t = try Typist()
        t.confirm("a")
        t.key("b")
        t.arrive()
        t.send()
        // The process is suspended for a minute right after.
        t.pair.now += 60_000
        t.pair.client.tick(now: t.pair.now)
        t.pair.outbox = []
        t.pair.drain()
        #expect(t.pair.client.statistics.pausesDetected == 1)
        #expect(t.line == "$ ab")
        #expect(t.statistics.guessesWrong == 0)
        t.remote("b")
        t.acknowledge()
        t.settled()
    }

    // MARK: Random schedules

    /// A remote line editor behind a network that loses, duplicates and reorders, a user
    /// who types, edits, presses Enter and sometimes types where nothing is echoed. At
    /// every step the terminal shows what the client believes it shows; once everything
    /// is acknowledged that is the server's screen, exactly.
    /// CPU-bound: its cases run one after the other, so that the tests with deadlines beside
    /// it (loopback sockets) are not starved.
    @Test(.serialized, arguments: Array(1...16) as [UInt64])
    func theTerminalEndsWithTheServersScreenWhateverWasGuessed(seed: UInt64) throws {
        var generator = SeededGenerator(seed: seed &* 7919)
        var config = MoshCore.Config.forTests
        config.prediction = seed % 4 == 0 ? .adaptive : .always
        var pair = try Pair(config: config)
        pair.server.screens = [0: HostScreen(cols: 80, rows: 24)]
        pair.server.echoAcknowledged = 0
        var shell = RemoteShell()
        struct InFlight {
            var at: UInt64
            var toServer: Bool
            var bytes: [UInt8]
        }
        var network: [InFlight] = []
        var typed: [UInt8] = []
        var processed = 0
        var lastServerSend: UInt64 = 0
        var lastSentState: UInt64 = 0
        var serverOwes = true
        var pendingEchoAcks: [(state: UInt64, at: UInt64)] = []
        var engine = HostScreen(cols: 80, rows: 24)
        let loss = Double(seed % 3) * 0.1
        let maxDelay = UInt64(20 + (seed % 5) * 40)
        let chaosUntil: UInt64 = 40_000
        let end: UInt64 = 52_000
        pair.server.produce(shell.start())

        func transmit(_ bytes: [UInt8], toServer: Bool, into network: inout [InFlight], now: UInt64, chaos: Bool) {
            if chaos, Double.random(in: 0..<1, using: &generator) < loss { return }
            let copies = chaos && Double.random(in: 0..<1, using: &generator) < 0.05 ? 2 : 1
            for _ in 0..<copies {
                let delay = chaos ? UInt64.random(in: maxDelay / 2...maxDelay, using: &generator) : 5
                network.append(InFlight(at: now + delay, toServer: toServer, bytes: bytes))
            }
        }

        while pair.now < end {
            pair.now += 1
            let chaos = pair.now < chaosUntil

            if chaos, Int.random(in: 0..<90, using: &generator) == 0 {
                let keys = RemoteShell.randomKeys(&generator)
                typed += keys
                pair.client.userInput(keys, now: pair.now)
            }
            // Output nobody typed for, now and then.
            if chaos, Int.random(in: 0..<1500, using: &generator) == 0 {
                pair.server.produce(shell.unprompted(screen: pair.server.screens![pair.server.newestState]!, &generator))
            }

            let due = network.filter { $0.at <= pair.now }
            network.removeAll { $0.at <= pair.now }
            for packet in due {
                if packet.toServer {
                    let before = pair.server.newestInput
                    pair.server.receive(packet.bytes)
                    if pair.server.newestInput != before {
                        // The remote program gets the new keys and answers at once; the
                        // acknowledgement of their echo follows 50 ms later.
                        let all = pair.server.typed
                        let output = shell.take(Array(all[processed...]), &generator)
                        processed = all.count
                        if !output.isEmpty { pair.server.produce(output) }
                        pendingEchoAcks.append((pair.server.newestInput, pair.now + 50))
                        serverOwes = true
                    }
                } else {
                    pair.client.receive(packet.bytes, now: pair.now)
                }
            }
            while let first = pendingEchoAcks.first, first.at <= pair.now {
                pair.server.echoAcknowledged = first.state
                pendingEchoAcks.removeFirst()
                serverOwes = true
            }

            pair.client.tick(now: pair.now)
            let fedBefore = pair.hostBytes.count
            for datagram in pair.drain() {
                transmit(datagram, toServer: true, into: &network, now: pair.now, chaos: chaos)
            }
            if pair.hostBytes.count > fedBefore {
                engine.feed(Array(pair.hostBytes[fedBefore...]))
                if let displayed = pair.client.displayedScreen, !engine.shows(displayed) {
                    Issue.record("seed \(seed) at \(pair.now): the terminal is not where the client thinks\n\(engine.differences(from: displayed))")
                    return
                }
            }

            if pair.now - lastServerSend >= 20, pair.server.newestState != pair.server.clientAcked || serverOwes {
                if serverOwes, pair.server.newestState == pair.server.clientAcked { pair.server.produce([]) }
                serverOwes = false
                var base = pair.server.clientAcked
                if lastSentState > base, lastSentState < pair.server.newestState, Bool.random(using: &generator) {
                    base = lastSentState
                }
                lastSentState = pair.server.newestState
                lastServerSend = pair.now
                let reply = seed % 2 == 0 ? UInt16(truncatingIfNeeded: pair.now &- 150) : MoshPacket.noTimestampReply
                for datagram in pair.server.frame(from: base, timestampReply: reply) {
                    transmit(datagram, toServer: false, into: &network, now: pair.now, chaos: chaos)
                }
            }
        }

        let expected = pair.server.screens![pair.server.newestState]!
        #expect(pair.server.typed == typed, "seed \(seed): input differs")
        #expect(pair.client.hostState == pair.server.newestState)
        #expect(engine.canonical == expected.canonical, "seed \(seed): the screen differs\n\(engine.differences(from: expected))")
        #expect(pair.client.confirmedScreen?.canonical == expected.canonical)
        #expect(pair.client.displayedScreen == pair.client.confirmedScreen, "seed \(seed): guesses are left")
        let statistics = pair.client.statistics
        #expect(statistics.hostDiffsRepainted == 0)
        #expect(statistics.hostDiffsNotModelled == 0)
        #expect(statistics.prediction.guessesMade > 100)
        #expect(statistics.prediction.guessesConfirmed + statistics.prediction.guessesWrong <= statistics.prediction.guessesMade)
        if seed % 4 != 0 {
            #expect(statistics.prediction.guessesShown > 20, "seed \(seed): \(statistics.prediction)")
            #expect(statistics.prediction.guessesConfirmed > 20, "seed \(seed): \(statistics.prediction)")
        }
    }
}

/// What runs on the far side in the random test: a line editor like a shell's, which
/// echoes what is typed (or not: a password prompt), inserts inside the line, and prints
/// output and a new prompt on Enter.
struct RemoteShell {
    var prompt = "$ "
    var line: [(text: String, width: Int)] = []
    var position = 0
    var echo = true

    mutating func start() -> [UInt8] { Array(self.prompt.utf8) }

    static func randomKeys(_ generator: inout SeededGenerator) -> [UInt8] {
        switch Int.random(in: 0..<40, using: &generator) {
        case 0...24:
            let letters = Array("abcdefghij klmnop -/.xyz")
            return Array(String(letters[Int.random(in: 0..<letters.count, using: &generator)]).utf8)
        case 25, 26: return Array(["漢", "字", "é", "→"][Int.random(in: 0..<4, using: &generator)].utf8)
        case 27...30: return [0x7f]
        case 31, 32: return Array("\u{1b}[D".utf8)
        case 33: return Array("\u{1b}[C".utf8)
        case 34, 35: return [0x0d]
        case 36: return [0x03]
        case 37: return Array("git status".utf8)
        case 38: return Array("ls\r".utf8)
        default: return [0x09]
        }
    }

    private var column: Int { self.prompt.count + self.line.prefix(self.position).reduce(0) { $0 + $1.width } }
    private var width: Int { self.prompt.count + self.line.reduce(0) { $0 + $1.width } }

    /// The line from `index` on, written at its place, and the cursor put back.
    private func redraw(from index: Int) -> String {
        let start = self.prompt.count + self.line.prefix(index).reduce(0) { $0 + $1.width }
        return "\u{1b}[\(start + 1)G" + self.line[index...].map(\.text).joined() + "\u{1b}[K\u{1b}[\(self.column + 1)G"
    }

    private mutating func newPrompt(_ generator: inout SeededGenerator) -> String {
        self.line = []
        self.position = 0
        var text = "\r\n"
        switch Int.random(in: 0..<6, using: &generator) {
        case 0:
            self.echo = false
            self.prompt = "Password: "
        case 1:
            self.echo = true
            self.prompt = String(repeating: "~", count: Int.random(in: 60...76, using: &generator)) + "> "
            text += "a line of output\r\n"
        default:
            self.echo = true
            self.prompt = ["$ ", "user@host:~/src$ ", "> "][Int.random(in: 0..<3, using: &generator)]
            for index in 0..<Int.random(in: 0...3, using: &generator) { text += "output \(index)\r\n" }
        }
        return text + self.prompt
    }

    /// The keys the server passed on; returns what the program prints.
    mutating func take(_ bytes: [UInt8], _ generator: inout SeededGenerator) -> [UInt8] {
        var out = ""
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1b, index + 2 < bytes.count {
                if self.echo {
                    if bytes[index + 2] == 0x44, self.position > 0 {
                        self.position -= 1
                        out += "\u{1b}[\(self.column + 1)G"
                    } else if bytes[index + 2] == 0x43, self.position < self.line.count {
                        self.position += 1
                        out += "\u{1b}[\(self.column + 1)G"
                    }
                }
                index += 3
                continue
            }
            var length = 1
            if byte >= 0xf0 { length = 4 } else if byte >= 0xe0 { length = 3 } else if byte >= 0xc0 { length = 2 }
            let text = String(decoding: bytes[index..<min(bytes.count, index + length)], as: UTF8.self)
            index += length
            switch byte {
            case 0x0d: out += self.newPrompt(&generator)
            case 0x03: out += "^C" + self.newPrompt(&generator)
            case 0x09: break
            case 0x7f:
                guard self.echo, self.position > 0 else { break }
                self.position -= 1
                self.line.remove(at: self.position)
                out += self.redraw(from: self.position)
            default:
                guard self.echo else { break }
                let cells = CharacterWidth.width(text.unicodeScalars.first!.value)
                // One row only: a full line takes no more.
                guard self.width + cells < 80 else { break }
                self.line.insert((text, cells), at: self.position)
                self.position += 1
                if self.position == self.line.count {
                    out += text
                } else {
                    out += self.redraw(from: self.position - 1)
                }
            }
        }
        return Array(out.utf8)
    }

    /// Something printed without a key: a status row, or the screen cleared and the line
    /// drawn again somewhere else.
    func unprompted(screen: HostScreen, _ generator: inout SeededGenerator) -> [UInt8] {
        if Bool.random(using: &generator) {
            return Array("\u{1b}[24;60Hstatus \(Int.random(in: 0..<100, using: &generator))\u{1b}[\(screen.cursorY + 1);\(self.column + 1)H".utf8)
        }
        return Array(("\u{1b}[H\u{1b}[2J" + self.prompt + self.line.map(\.text).joined() + "\u{1b}[\(self.column + 1)G").utf8)
    }
}
