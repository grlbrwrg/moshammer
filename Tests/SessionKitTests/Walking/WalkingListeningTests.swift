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
