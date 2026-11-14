import Testing

@testable import SessionKit

@Suite struct WalkingCoordinatorTests {
    private typealias Output = WalkingCoordinator.Output

    private let backend = WalkingCoordinator.Agent(id: "b", name: "Backend")
    private let app = WalkingCoordinator.Agent(id: "a", name: "App")
    private let instruction = " " + WalkingMarker.instruction

    private func two(readBack: Bool = false) -> WalkingCoordinator {
        var configuration = WalkingCoordinator.Configuration()
        configuration.readBack = readBack
        return WalkingCoordinator(agents: [backend, app], configuration: configuration)
    }

    @Test func aSummaryIsSpokenWithTheNameAndTheReplyGoesToThatAgent() {
        var c = two()
        #expect(c.handle(.pane(agent: "b", .summary("The tests pass."))) == [.speak("Backend: The tests pass.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.isListening)
        #expect(c.handle(.heard("Good, now push it.")) == [.send(agent: "b", text: "Good, now push it." + instruction), .cue(.sent)])
        #expect(c.isIdle)
    }

    @Test func silenceInTheWindowSendsNothing() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .summary("Done.")))
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("")) == [.cue(.dropped)])
        #expect(c.isIdle)
    }

    @Test func readOutsWaitForEachOther() {
        var c = two()
        #expect(c.handle(.pane(agent: "b", .summary("One."))) == [.speak("Backend: One.", agent: "b")])
        #expect(c.handle(.pane(agent: "a", .summary("Two."))).isEmpty)
        #expect(c.handle(.pane(agent: "a", .askingPermission)).isEmpty)
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // A reply in the window still goes to the one that spoke, then the next is read.
        #expect(c.handle(.heard("okay thanks")) == [
            .send(agent: "b", text: "okay thanks" + instruction), .cue(.sent), .speak("App: Two.", agent: "a"),
        ])
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("")) == [.cue(.dropped), .speak("App is waiting for permission.", agent: "a")])
        // An announcement does not open the microphone.
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.isIdle)
    }

    @Test func theButtonOpensTheMicrophoneForTheAgentLastTalkedTo() {
        var c = two()
        _ = c.handle(.pane(agent: "a", .summary("Hello.")))
        _ = c.handle(.speechFinished)
        _ = c.handle(.heard("carry on"))
        #expect(c.handle(.button) == [.cue(.listening), .listen(window: 8)])
        #expect(c.handle(.heard("and add a test")) == [.send(agent: "a", text: "and add a test" + instruction), .cue(.sent)])
    }

    @Test func aNameAtTheStartChoosesTheAgent() {
        var c = two()
        _ = c.handle(.button)
        #expect(c.handle(.heard("Backend, run the tests")) == [.send(agent: "b", text: "run the tests" + instruction), .cue(.sent)])
        // Also in a reply window of the other agent.
        _ = c.handle(.pane(agent: "b", .summary("Green.")))
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("app: Build it")) == [.send(agent: "a", text: "Build it" + instruction), .cue(.sent)])
    }

    @Test(arguments: ["PM, give me a status update", "P.M. give me a status update", "p m give me a status update", "Pm: give me a status update"])
    func aNameIsHeardHoweverItIsSpelled(transcript: String) {
        var c = WalkingCoordinator(agents: [.init(id: "p", name: "PM"), .init(id: "b", name: "Backend")])
        _ = c.handle(.button)
        #expect(c.handle(.heard(transcript)) == [.send(agent: "p", text: "give me a status update" + instruction), .cue(.sent)])
        _ = c.handle(.button)
        #expect(c.handle(.heard("Back end, run the tests")) == [.send(agent: "b", text: "run the tests" + instruction), .cue(.sent)])
        // A word that only begins like a name is not one.
        _ = c.handle(.button)
        #expect(c.handle(.heard("Backends are slow")) == [.send(agent: "b", text: "Backends are slow" + instruction), .cue(.sent)])
    }

    @Test func theLongestNameWins() {
        var c = WalkingCoordinator(agents: [
            .init(id: "1", name: "Back end"), .init(id: "2", name: "Back end two"),
        ])
        _ = c.handle(.button)
        #expect(c.handle(.heard("back end two go on")) == [.send(agent: "2", text: "go on" + instruction), .cue(.sent)])
    }

    @Test func onlyANameOpensTheMicrophoneAgainForThatAgent() {
        var c = two()
        _ = c.handle(.button)
        #expect(c.handle(.heard("App")) == [.cue(.listening), .listen(window: 8)])
        #expect(c.handle(.heard("show me the diff")) == [.send(agent: "a", text: "show me the diff" + instruction), .cue(.sent)])
    }

    @Test func withoutAnAgentToTalkToTheNamesAreSaid() {
        var c = two()
        _ = c.handle(.button)
        #expect(c.handle(.heard("run the tests")) == [.cue(.dropped), .speak("Say the agent's name first: Backend, App.", agent: nil)])
        // With one agent there is nothing to choose.
        var one = WalkingCoordinator(agents: [backend])
        _ = one.handle(.button)
        #expect(one.handle(.heard("run the tests")) == [.send(agent: "b", text: "run the tests" + instruction), .cue(.sent)])
    }

    @Test func repeatSaysTheLastReadOutAgain() {
        var c = two()
        _ = c.handle(.button)
        #expect(c.handle(.heard("Repeat.")) == [.speak("Nothing to repeat.", agent: nil)])
        _ = c.handle(.speechFinished)
        _ = c.handle(.pane(agent: "b", .summary("The tests pass.")))
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("say again")) == [.speak("Backend: The tests pass.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // A sentence that only contains the word is a message.
        #expect(c.handle(.heard("repeat the last step")) == [.send(agent: "b", text: "repeat the last step" + instruction), .cue(.sent)])
    }

    @Test func statusNamesEveryAgent() {
        var c = two()
        _ = c.handle(.activity(agent: "b", .working))
        _ = c.handle(.pane(agent: "a", .askingPermission))
        _ = c.handle(.speechFinished)
        _ = c.handle(.button)
        #expect(c.handle(.heard("status")) == [.speak("Backend is working. App is waiting for permission.", agent: nil)])
        _ = c.handle(.speechFinished)
        _ = c.handle(.activity(agent: "a", .idle))
        _ = c.handle(.button)
        #expect(c.handle(.heard("Status")) == [.speak("Backend is working. App is idle.", agent: nil)])
    }

    @Test func theButtonSkipsAReadOutAndSoDoesTheWord() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .summary("A long story.")))
        #expect(c.handle(.button) == [.stopSpeaking])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // "skip" in the window: nothing is sent.
        #expect(c.handle(.heard("skip")).isEmpty)
        #expect(c.isIdle)

        _ = c.handle(.pane(agent: "b", .summary("Another.")))
        #expect(c.handle(.heardWhileSpeaking("and then we went")).isEmpty)
        #expect(c.handle(.heardWhileSpeaking("Skip")) == [.stopSpeaking])
        // Not while nothing is spoken.
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heardWhileSpeaking("skip")).isEmpty)
    }

    @Test func theButtonEndsTheListening() {
        var c = two()
        _ = c.handle(.button)
        #expect(c.handle(.button) == [.stopListening])
        #expect(c.isListening)
        #expect(c.handle(.heard("")) == [.cue(.dropped)])
    }

    @Test func withReadBackTheMessageIsRepeatedAndCanBeCancelled() {
        var c = two(readBack: true)
        _ = c.handle(.pane(agent: "b", .summary("Done.")))
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("delete the branch")) == [.speak("To Backend: delete the branch", agent: nil)])
        #expect(c.handle(.speechFinished) == [.listen(window: 2)])
        #expect(c.handle(.heard("Cancel")) == [.cue(.dropped)])
        #expect(c.isIdle)

        _ = c.handle(.button)
        _ = c.handle(.heard("backend keep the branch"))
        _ = c.handle(.speechFinished)
        // Silence, or anything but "cancel": sent.
        #expect(c.handle(.heard("")) == [.send(agent: "b", text: "keep the branch" + instruction), .cue(.sent)])

        _ = c.handle(.button)
        _ = c.handle(.heard("backend drop it"))
        #expect(c.handle(.button) == [.stopSpeaking, .cue(.dropped)])
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.isIdle)
    }

    @Test func noticesAreSpokenWithoutAWindow() {
        var c = two()
        #expect(c.handle(.notice("Connection to the host lost.")) == [.speak("Connection to the host lost.", agent: nil)])
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.handle(.pane(agent: "b", .finishedSilently)) == [.speak("Backend finished, without a summary.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
    }

    @Test func eventsOfUnknownAgentsAreIgnoredAndTheQueueIsBounded() {
        var c = two()
        #expect(c.handle(.pane(agent: "zzz", .summary("?"))).isEmpty)
        _ = c.handle(.pane(agent: "b", .summary("0")))
        for n in 1...12 { _ = c.handle(.pane(agent: "b", .summary("\(n)"))) }
        var spoken: [String] = []
        while true {
            let out = c.handle(.speechFinished) + c.handle(.heard("skip"))
            guard let next = out.compactMap({ output -> String? in
                if case .speak(let text, _) = output { return text }
                return nil
            }).first else { break }
            spoken.append(next)
        }
        #expect(spoken == (5...12).map { "Backend: \($0)" })
    }

    @Test func aTabsVoiceWinsOverItsSessions() {
        let voices = ["work/backend": "ava", "work": "daniel", "other/app": ""]
        #expect(WalkingVoices.voice(session: "work", tab: "backend", in: voices) == "ava")
        #expect(WalkingVoices.voice(session: "work", tab: "app", in: voices) == "daniel")
        #expect(WalkingVoices.voice(session: "other", tab: "app", in: voices) == nil)
        #expect(WalkingVoices.voice(session: "none", tab: "x", in: [:]) == nil)
        #expect(WalkingVoices.key(session: "my work", tab: "Tab #1") == "my work/Tab #1")
    }
}
