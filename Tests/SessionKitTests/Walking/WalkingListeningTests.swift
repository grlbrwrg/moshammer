import Testing

@testable import SessionKit

@Suite struct WalkingListeningTests {
    @Test func silenceInTheWindowEndsWithNothing() {
        let listening = WalkingListening(window: 5, time: 100)
        #expect(listening.deadline == 105)
        #expect(listening.result(time: 104.9) == nil)
        #expect(listening.result(time: 105) == "")
    }

    @Test func aPauseAfterTheLastWordEndsTheMessage() {
        var listening = WalkingListening(window: 5, time: 100)
        listening.heard("run", time: 103)
        #expect(listening.deadline == 104.6)
        listening.heard("run the tests", time: 104)
        // The same text again is no new word.
        listening.heard(" run the tests ", time: 105)
        #expect(listening.deadline == 105.6)
        // Past the window by now: the window only waits for the first word.
        #expect(listening.result(time: 105.5) == nil)
        #expect(listening.result(time: 105.6) == "run the tests")
    }

    @Test func aVoiceHoldsTheWindowOpenUntilItsWordsCanArrive() {
        var listening = WalkingListening(window: 5, time: 100)
        #expect(!listening.heardVoice)
        listening.sound(level: 0.2, time: 101)
        #expect(listening.deadline == 105)
        // Spoken from 103 to 104.5; the recogniser reports about 4 s later.
        listening.sound(level: 0.6, time: 103)
        listening.sound(level: 0.7, time: 104.5)
        #expect(listening.heardVoice)
        #expect(listening.deadline == 109.5)
        #expect(listening.result(time: 106) == nil)
        listening.heard("what token is it", time: 108.5)
        #expect(listening.deadline == 110.1)
        #expect(listening.result(time: 110.1) == "what token is it")
    }

    @Test func aVoiceAfterTheLastWordsExtendsTheMessage() {
        var listening = WalkingListening(window: 5, time: 0)
        listening.heard("give me the", time: 4)
        // Still speaking while the next burst of words is on its way.
        listening.sound(level: 0.6, time: 5.5)
        #expect(listening.result(time: 5.7) == nil)
        #expect(listening.deadline == 7.1)
        listening.sound(level: 0.1, time: 6)
        #expect(listening.deadline == 7.1)
    }

    @Test func noiseWithoutWordsDoesNotKeepTheMicrophoneOpen() {
        var listening = WalkingListening(window: 5, time: 0)
        for tenth in 0...400 { listening.sound(level: 0.8, time: Double(tenth) / 10) }
        // Without words: the window and twice the recogniser's lag.
        #expect(listening.deadline == 15)
        listening.heard("stop", time: 14)
        // With words: noise counts for the recogniser's lag after the last of them.
        #expect(listening.deadline == 20.6)
    }

    @Test func aMessageIsCutAtTheLongestLength() {
        var listening = WalkingListening(window: 5, time: 0)
        for second in 1...70 { listening.heard(String(repeating: "word ", count: second), time: Double(second)) }
        #expect(listening.deadline == 60)
        #expect(listening.result(time: 60)?.hasPrefix("word word") == true)
    }

    @Test(arguments: [
        ("zellij attach -c work", "work"),
        ("zellij attach 'my work'", "my work"),
        ("zellij a -c \"it's\"", "it's"),
        ("exec zellij attach --create main", "main"),
        ("/home/alice/.cargo/bin/zellij attach -c dev", "dev"),
        ("zellij --session work", "work"),
        ("zellij -s work attach", "work"),
        ("zellij attach back\\ end", "back end"),
    ])
    func theSessionOfAStartupCommand(command: String, name: String) {
        #expect(ZellijSessions.sessionName(inStartupCommand: command) == name)
    }

    @Test(arguments: [
        "", "bash", "tmux attach", "zellij", "zellij attach", "zellij attach -c", "zellij list-sessions",
        "zellij attach $NAME", "zellij attach work; ls", "zellij attach 'open", "zellij attach --index 2",
        "zellij attach work options --theme x", "cd src && zellij attach work",
    ])
    func commandsWithoutASession(command: String) {
        #expect(ZellijSessions.sessionName(inStartupCommand: command) == nil)
    }

    @Test func whatTheAppWritesIsReadBack() throws {
        for name in ["work", "my work", "it's", "a\"b"] {
            #expect(ZellijSessions.sessionName(inStartupCommand: try ZellijSessions.attachCommand(name: name)) == name)
            #expect(ZellijSessions.sessionName(inStartupCommand: try ZellijSessions.attachOrCreateCommand(name: name)) == name)
        }
    }
}
