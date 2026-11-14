import Testing

@testable import SessionKit

@Suite struct WalkingListeningTests {
    /// Levels ten times a second from `from` to `to`.
    private func feed(_ listening: inout WalkingListening, level: Double, from: Double, to: Double) {
        var time = from
        while time < to - 0.001 {
            listening.sound(level: level, time: time)
            time += 0.1
        }
    }

    @Test func silenceInTheWindowEndsWithNothing() {
        var listening = WalkingListening(window: 5, time: 100)
        #expect(listening.deadline == 105)
        feed(&listening, level: 0.01, from: 100.5, to: 105)
        #expect(!listening.heardVoice)
        #expect(listening.result(time: 104.9) == nil)
        #expect(listening.result(time: 105) == "")
    }

    @Test func withoutALevelAPauseAfterTheLastWordsEndsTheMessage() {
        var listening = WalkingListening(window: 5, time: 100)
        listening.heard("run", time: 103)
        #expect(listening.deadline == 105)
        listening.heard("run the tests", time: 104)
        // The same text again is no new word.
        listening.heard(" run the tests ", time: 105)
        #expect(listening.deadline == 106)
        #expect(listening.result(time: 105.9) == nil)
        #expect(listening.result(time: 106) == "run the tests")
    }

    /// As on the device: a quiet voice (levels of 0.1 to 0.3), the recogniser's first
    /// words 4 s after the microphone opened and no more until it is closed.
    @Test func aLongMessageIsNotCutWhileTheUserSpeaks() {
        var listening = WalkingListening(window: 5, time: 0)
        feed(&listening, level: 0, from: 0.5, to: 1)
        feed(&listening, level: 0.2, from: 1, to: 6)
        listening.heard("I meant keeping the ticket", time: 4.05)
        // A breath.
        feed(&listening, level: 0.01, from: 6, to: 7)
        #expect(listening.result(time: 7) == nil)
        feed(&listening, level: 0.15, from: 7, to: 12)
        #expect(listening.result(time: 12) == nil)
        feed(&listening, level: 0.01, from: 12, to: 14)
        #expect(abs(listening.deadline - 13.9) < 0.001)
        #expect(listening.result(time: 13.8) == nil)
        #expect(listening.result(time: 13.95) == "I meant keeping the ticket")
    }

    @Test func aShortReplyEndsSoonAfterItWithoutWaitingForTheRecogniser() {
        var listening = WalkingListening(window: 5, time: 0)
        feed(&listening, level: 0, from: 0.5, to: 1)
        feed(&listening, level: 0.2, from: 1, to: 1.6)
        feed(&listening, level: 0, from: 1.6, to: 4)
        #expect(listening.heardVoice)
        // No words yet: the app lets the recogniser finish them (`heardVoice`).
        #expect(abs(listening.deadline - 3.5) < 0.001)
        #expect(listening.result(time: 3.6) == "")
    }

    @Test func oneLoudMomentIsNotAVoice() {
        var listening = WalkingListening(window: 5, time: 0)
        feed(&listening, level: 0, from: 0.5, to: 1)
        listening.sound(level: 0.9, time: 1)
        feed(&listening, level: 0, from: 1.1, to: 2)
        #expect(!listening.heardVoice)
        #expect(listening.deadline == 5)
    }

    @Test func steadyNoiseIsNotAVoice() {
        var listening = WalkingListening(window: 5, time: 0)
        // A road: loud from the first moment, wavering a little.
        var time = 0.5
        while time < 5 {
            listening.sound(level: 0.5 + (Int(time * 10) % 2 == 0 ? 0.02 : 0), time: time)
            time += 0.1
        }
        #expect(!listening.heardVoice)
        #expect(listening.deadline == 5)
        // A voice over it is one.
        feed(&listening, level: 0.7, from: 5, to: 5.5)
        #expect(listening.heardVoice)
    }

    @Test func aLevelThatNeverBecomesWordsStopsCounting() {
        var listening = WalkingListening(window: 5, time: 0)
        feed(&listening, level: 0, from: 0.5, to: 1)
        // Something loud that starts after the microphone opened and does not stop.
        feed(&listening, level: 0.8, from: 1, to: 40)
        // Without words: the window and the recogniser's lag, then the pause.
        #expect(listening.deadline == 17)
        listening.heard("stop", time: 16)
        #expect(listening.deadline == 28)
    }

    @Test func talkingOverAReadOutCountsAsAVoiceFromTheStart() {
        var listening = WalkingListening(window: 5, time: 0)
        listening.spoke(time: 0)
        #expect(listening.heardVoice)
        #expect(listening.deadline == 2)
        feed(&listening, level: 0.02, from: 0, to: 0.3)
        feed(&listening, level: 0.25, from: 0.3, to: 3)
        #expect(abs(listening.deadline - 4.9) < 0.001)
    }

    @Test func theGateWantsAFewLevelsInARow() {
        var gate = WalkingVoiceGate(run: 3)
        let answers = [0.02, 0.3, 0.3, 0.3, 0.03].map { gate.isVoice(level: $0) }
        #expect(answers == [false, false, false, true, false])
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
