import Testing

@testable import SessionKit

@Suite struct WalkingStopWordTests {
    /// The times of the tests are on a grid of 0.1 s, so the thresholds are set between
    /// two of its points: a sum of tenths is not exact.
    private func stopWord() -> WalkingStopWord {
        var configuration = WalkingStopWord.Configuration()
        configuration.quiet = 0.25
        configuration.interval = 1.45
        configuration.again = 0.75
        return WalkingStopWord(configuration: configuration)
    }

    /// Levels ten times a second from `from` to `to`; the times at which the recogniser
    /// is to be asked.
    private func feed(_ word: inout WalkingStopWord, level: Double, from: Double, to: Double) -> [Double] {
        var asked: [Double] = []
        var time = from
        while time < to - 0.001 {
            if word.sound(level: level, time: time) { asked.append((time * 10).rounded() / 10) }
            time += 0.1
        }
        return asked
    }

    @Test(arguments: ["stop", "Stop.", "STOP!", " stop ", "Stop, stop.", "Okay, stop.", "And now stop"])
    func stopAtTheEndOfAFewWordsIsTheStopWord(text: String) {
        #expect(WalkingStopWord.isStop(text))
    }

    @Test(arguments: [
        "", "…", "stopped", "bus stops", "stop it", "Stop the server", "nonstop",
        "I told him he should stop", "understood", "okay", "skip",
    ])
    func anythingElseIsNot(text: String) {
        #expect(!WalkingStopWord.isStop(text))
    }

    @Test func silenceAsksNothing() {
        var word = stopWord()
        #expect(feed(&word, level: 0.02, from: 0, to: 30).isEmpty)
    }

    @Test func aSoundIsAskedAboutWhenItIsOverAndOnceMore() {
        var word = stopWord()
        #expect(feed(&word, level: 0.02, from: 0, to: 1).isEmpty)
        // A word of half a second.
        #expect(feed(&word, level: 0.3, from: 1, to: 1.5).isEmpty)
        // The last loud level was at 1.4: asked 0.3 s after it, and again later for a
        // recogniser that had not taken all of the sound yet.
        #expect(feed(&word, level: 0.02, from: 1.5, to: 10) == [1.7, 2.5])
    }

    @Test func aSingleLoudLevelIsNoSound() {
        var word = stopWord()
        _ = feed(&word, level: 0.02, from: 0, to: 1)
        _ = feed(&word, level: 0.5, from: 1, to: 1.1)
        #expect(feed(&word, level: 0.02, from: 1.1, to: 5).isEmpty)
    }

    @Test func aSoundThatGoesOnIsAskedAboutAgainAndAgain() {
        var word = stopWord()
        _ = feed(&word, level: 0.02, from: 0, to: 1)
        // Wind: the first loud level that counts is at 1.1 (two in a row).
        #expect(feed(&word, level: 0.3, from: 1, to: 5) == [2.6, 4.1])
        #expect(feed(&word, level: 0.02, from: 5, to: 10) == [5.2, 6])
    }

    @Test func aNewSoundPutsOffTheSecondAsking() {
        var word = stopWord()
        _ = feed(&word, level: 0.02, from: 0, to: 1)
        _ = feed(&word, level: 0.3, from: 1, to: 1.5)
        #expect(feed(&word, level: 0.02, from: 1.5, to: 2) == [1.7])
        // Another word before the second asking: that one is asked about on its own.
        #expect(feed(&word, level: 0.3, from: 2, to: 2.4).isEmpty)
        #expect(feed(&word, level: 0.02, from: 2.4, to: 10) == [2.6, 3.4])
    }
}
