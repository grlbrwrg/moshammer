import Testing

@testable import SessionKit

@Suite struct WalkingCoordinatorTests {
    private typealias Output = WalkingCoordinator.Output

    private let backend = WalkingCoordinator.Agent(id: "b", name: "Backend")
    private let app = WalkingCoordinator.Agent(id: "a", name: "App")
    private let instruction = " " + WalkingMessage.hint

    /// A whole turn of an agent: what it says, then its end.
    private func turn(_ c: inout WalkingCoordinator, _ agent: String, _ text: String) -> [Output] {
        c.handle(.pane(agent: agent, .said(text))) + c.handle(.pane(agent: agent, .finished(spoke: true)))
    }

    private func two(readBack: Bool = false) -> WalkingCoordinator {
        var configuration = WalkingCoordinator.Configuration()
        configuration.readBack = readBack
        return WalkingCoordinator(agents: [backend, app], configuration: configuration)
    }

    @Test func aTurnIsSpokenWithTheNameAndTheReplyGoesToThatAgent() {
        var c = two()
        #expect(turn(&c, "b", "The tests pass.") == [.speak("Backend: The tests pass.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.isListening)
        #expect(c.handle(.heard("Good, now push it.")) == [.send(agent: "b", text: "Good, now push it." + instruction), .cue(.sent)])
        #expect(c.isIdle)
    }

    @Test func silenceInTheWindowSendsNothing() {
        var c = two()
        _ = turn(&c, "b", "Done.")
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("")) == [.cue(.dropped)])
        #expect(c.isIdle)
    }

    @Test func readOutsWaitForEachOther() {
        var c = two()
        #expect(turn(&c, "b", "One.") == [.speak("Backend: One.", agent: "b")])
        #expect(turn(&c, "a", "Two.").isEmpty)
        #expect(c.handle(.pane(agent: "a", .waiting)).isEmpty)
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // A reply in the window still goes to the one that spoke, then the next is read.
        #expect(c.handle(.heard("okay thanks")) == [
            .send(agent: "b", text: "okay thanks" + instruction), .cue(.sent), .speak("App: Two.", agent: "a"),
        ])
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("")) == [.cue(.dropped), .speak("App is waiting for you.", agent: "a")])
        // An announcement does not open the microphone.
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.isIdle)
    }

    @Test func theButtonOpensTheMicrophoneForTheAgentLastTalkedTo() {
        var c = two()
        _ = turn(&c, "a", "Hello.")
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
        _ = turn(&c, "b", "Green.")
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
        _ = turn(&c, "b", "The tests pass.")
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("say again")) == [.speak("Backend: The tests pass.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // A sentence that only contains the word is a message.
        #expect(c.handle(.heard("repeat the last step")) == [.send(agent: "b", text: "repeat the last step" + instruction), .cue(.sent)])
    }

    @Test func statusNamesEveryAgent() {
        var c = two()
        _ = c.handle(.activity(agent: "b", .working))
        _ = c.handle(.pane(agent: "a", .waiting))
        _ = c.handle(.speechFinished)
        _ = c.handle(.button)
        #expect(c.handle(.heard("status")) == [.speak("Backend is working. App is waiting for permission.", agent: nil)])
        _ = c.handle(.speechFinished)
        _ = c.handle(.activity(agent: "a", .idle))
        _ = c.handle(.button)
        #expect(c.handle(.heard("Status")) == [.speak("Backend is working. App is idle.", agent: nil)])
    }

    @Test func theButtonSkipsAReadOut() {
        var c = two()
        _ = turn(&c, "b", "A long story.")
        #expect(c.handle(.button) == [.stopSpeaking])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        // "skip" in the window: nothing is sent.
        #expect(c.handle(.heard("skip")).isEmpty)
        #expect(c.isIdle)
    }

    @Test func stopEndsAnAgentsTurnLikeTheButton() {
        var c = two()
        #expect(c.handle(.pane(agent: "b", .said("A long story."))) == [.speak("Backend: A long story.", agent: "b")])
        #expect(c.handle(.stopWord) == [.stopSpeaking])
        // The rest of the turn is not read, and the microphone opens for that agent.
        #expect(c.handle(.pane(agent: "b", .said("And more."))).isEmpty)
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("No, do it the other way")) == [.send(agent: "b", text: "No, do it the other way" + instruction), .cue(.sent)])
        #expect(c.handle(.pane(agent: "b", .said("Still more."))).isEmpty)
        #expect(c.isIdle)
    }

    @Test func afterStopSilenceSendsNothingAndTheTurnStaysSkipped() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .said("A long story.")))
        _ = c.handle(.pane(agent: "a", .said("Mine is short.")))
        #expect(c.handle(.stopWord) == [.stopSpeaking])
        _ = c.handle(.speechFinished)
        // Nothing is read again; the next agent follows.
        #expect(c.handle(.heard("")) == [.cue(.dropped), .speak("App: Mine is short.", agent: "a")])
    }

    @Test func stopEndsTheAppsOwnWordsWithoutOpeningTheMicrophone() {
        var c = WalkingCoordinator(agents: [backend])
        #expect(c.handle(.notice("Connection lost.")) == [.speak("Connection lost.", agent: nil)])
        #expect(c.handle(.stopWord) == [.stopSpeaking])
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.isIdle)
    }

    @Test func stopDropsAMessageThatIsReadBack() {
        var c = two(readBack: true)
        _ = turn(&c, "b", "Done.")
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("delete the branch")) == [.speak("To Backend: delete the branch", agent: nil)])
        #expect(c.handle(.stopWord) == [.stopSpeaking, .cue(.dropped)])
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.isIdle)
    }

    /// A question on an agent's screen is answered there (ADR 0024). Text typed into it
    /// with Enter would pick whatever answer is marked (docs/security-audit.md, F12).
    @Test func nothingIsTypedIntoAnAgentThatAsksAQuestion() {
        var c = two()
        _ = c.handle(.pane(agent: "a", .waiting))
        _ = c.handle(.speechFinished)
        _ = c.handle(.button)
        #expect(c.handle(.heard("App, yes go ahead")) == [
            .cue(.dropped), .speak("App is waiting for you. Nothing was sent.", agent: nil),
        ])
        #expect(c.handle(.speechFinished).isEmpty)
        // The other agent is talked to as before.
        _ = c.handle(.button)
        #expect(c.handle(.heard("Backend, run the tests")) == [.send(agent: "b", text: "run the tests" + instruction), .cue(.sent)])
        // Answered on the phone: the agent works again and takes messages.
        _ = c.handle(.activity(agent: "a", .working))
        _ = c.handle(.button)
        #expect(c.handle(.heard("App, and the linter")) == [.send(agent: "a", text: "and the linter" + instruction), .cue(.sent)])
    }

    @Test func aQuestionThatComesUpWhileAMessageIsReadBackStopsIt() {
        var c = two(readBack: true)
        _ = turn(&c, "b", "Done.")
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("delete the branch")) == [.speak("To Backend: delete the branch", agent: nil)])
        _ = c.handle(.speechFinished)
        _ = c.handle(.pane(agent: "b", .waiting))
        #expect(c.handle(.heard("")) == [
            .cue(.dropped), .speak("Backend is waiting for you. Nothing was sent.", agent: nil),
        ])
        // With a question already there, the message is not read back first.
        _ = c.handle(.speechFinished)
        #expect(c.handle(.speechFinished).isEmpty)
        _ = c.handle(.button)
        #expect(c.handle(.heard("Backend, yes")) == [
            .cue(.dropped), .speak("Backend is waiting for you. Nothing was sent.", agent: nil),
        ])
    }

    @Test func stopDoesNothingWhileNothingIsSpoken() {
        var c = two(readBack: true)
        #expect(c.handle(.stopWord).isEmpty)
        _ = turn(&c, "b", "Done.")
        _ = c.handle(.speechFinished)
        // The microphone is open: the word is part of what is said there.
        #expect(c.handle(.stopWord).isEmpty)
        #expect(c.isListening)
        _ = c.handle(.heard("delete the branch"))
        _ = c.handle(.speechFinished)
        // Waiting for "cancel".
        #expect(c.handle(.stopWord).isEmpty)
        #expect(c.isListening)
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
        _ = turn(&c, "b", "Done.")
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
        #expect(c.handle(.pane(agent: "b", .finished(spoke: false))) == [.speak("Backend finished.", agent: "b")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
    }

    @Test func eventsOfUnknownAgentsAreIgnoredAndTheQueueIsBounded() {
        var c = two()
        #expect(c.handle(.pane(agent: "zzz", .said("?"))).isEmpty)
        #expect(c.handle(.pane(agent: "zzz", .finished(spoke: true))).isEmpty)
        _ = c.handle(.notice("0"))
        for n in 1...12 { _ = c.handle(.notice("\(n)")) }
        var spoken: [String] = []
        while case .speak(let text, _)? = c.handle(.speechFinished).first { spoken.append(text) }
        #expect(spoken == (5...12).map(String.init))
    }

    @Test func whatAnAgentSaysIsSpokenAsItArrivesAndTheMicrophoneOpensAtTheEndOfItsTurn() {
        var c = two()
        #expect(c.handle(.pane(agent: "b", .said("I will look."))) == [.speak("Backend: I will look.", agent: "b")])
        // More while the first is spoken: one stretch, without the name again.
        #expect(c.handle(.pane(agent: "b", .said("Found it."))).isEmpty)
        #expect(c.handle(.pane(agent: "b", .said("Fixing."))).isEmpty)
        #expect(c.handle(.speechFinished) == [.speak("Found it. Fixing.", agent: "b")])
        // The turn goes on: no microphone yet.
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.handle(.pane(agent: "b", .said("Done."))) == [.speak("Done.", agent: "b")])
        #expect(c.handle(.pane(agent: "b", .finished(spoke: true))).isEmpty)
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("thanks")) == [.send(agent: "b", text: "thanks" + instruction), .cue(.sent)])
        // The next turn begins with the name.
        #expect(c.handle(.pane(agent: "b", .said("Welcome."))) == [.speak("Backend: Welcome.", agent: "b")])
    }

    @Test func aTurnThatEndsAfterItsWordsWereSpokenOpensTheMicrophoneAtOnce() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .said("Done.")))
        #expect(c.handle(.speechFinished).isEmpty)
        #expect(c.handle(.pane(agent: "b", .finished(spoke: true))) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("good")) == [.send(agent: "b", text: "good" + instruction), .cue(.sent)])
    }

    @Test func twoAgentsTalkingAreToldApartByName() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .said("One.")))
        #expect(c.handle(.pane(agent: "a", .said("Two."))).isEmpty)
        #expect(c.handle(.pane(agent: "b", .said("Three."))).isEmpty)
        #expect(c.handle(.speechFinished) == [.speak("App: Two.", agent: "a")])
        #expect(c.handle(.speechFinished) == [.speak("Backend: Three.", agent: "b")])
        // Backend ends while it is spoken; App ended while someone else was: it is
        // announced, so that the reply window is not taken for another's.
        #expect(c.handle(.pane(agent: "a", .finished(spoke: true))).isEmpty)
        #expect(c.handle(.pane(agent: "b", .finished(spoke: true))).isEmpty)
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("")) == [.cue(.dropped), .speak("App finished.", agent: "a")])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("go on")) == [.send(agent: "a", text: "go on" + instruction), .cue(.sent)])
    }

    @Test func theButtonSkipsTheRestOfAnAgentsTurnAndOpensTheMicrophoneForIt() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .said("A long story.")))
        _ = c.handle(.pane(agent: "b", .said("It goes on.")))
        _ = c.handle(.pane(agent: "a", .said("Hello.")))
        #expect(c.handle(.button) == [.stopSpeaking])
        #expect(c.handle(.speechFinished) == [.cue(.listening), .listen(window: 5)])
        #expect(c.handle(.heard("stop that and run the tests")) == [
            .send(agent: "b", text: "stop that and run the tests" + instruction), .cue(.sent), .speak("App: Hello.", agent: "a"),
        ])
        // More of the skipped turn is not spoken; its end is announced.
        #expect(c.handle(.pane(agent: "b", .said("And on."))).isEmpty)
        _ = c.handle(.speechFinished)
        #expect(c.handle(.pane(agent: "b", .finished(spoke: true))) == [.speak("Backend finished.", agent: "b")])
        _ = c.handle(.speechFinished)
        _ = c.handle(.heard(""))
        // The next turn is spoken again.
        #expect(c.handle(.pane(agent: "b", .said("Tests pass."))) == [.speak("Backend: Tests pass.", agent: "b")])
    }

    @Test func repeatSaysTheWholeLastTurn() {
        var c = two()
        _ = c.handle(.pane(agent: "b", .said("One.")))
        _ = c.handle(.speechFinished)
        _ = c.handle(.pane(agent: "b", .said("Two.")))
        _ = c.handle(.pane(agent: "b", .finished(spoke: true)))
        _ = c.handle(.speechFinished)
        #expect(c.handle(.heard("repeat")) == [.speak("Backend: One. Two.", agent: "b")])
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
