import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

/// The mic key's touch in push-to-talk mode.
@Suite struct VoiceHoldGestureTests {
    private typealias Output = VoiceHoldGesture.Output

    /// Feeds inputs and collects what comes out.
    private func run(_ inputs: [VoiceHoldGesture.Input]) -> [Output] {
        var gesture = VoiceHoldGesture()
        return inputs.flatMap { gesture.handle($0) }
    }

    @Test func defaults() {
        let c = VoiceHoldGesture.Configuration()
        #expect(c.holdDelay == 0.15)
        #expect(c.moveSlop == 10)
        #expect(c.cancelDistance == 60)
        #expect(VoiceHoldGesture().deadline == nil)
    }

    @Test func holdStartsAfterTheDelayAndReleaseEndsIt() {
        var g = VoiceHoldGesture()
        #expect(g.handle(.down(x: 100, y: 700, time: 10)) == [.touched])
        #expect(g.deadline == 10.15)
        #expect(!g.isHolding)
        // The timer may fire a little early: nothing yet.
        #expect(g.handle(.tick(time: 10.1)).isEmpty)
        #expect(g.deadline == 10.15)
        #expect(g.handle(.tick(time: 10.15)) == [.began])
        #expect(g.isHolding)
        #expect(g.deadline == nil)
        // A resting finger drifts a little.
        #expect(g.handle(.moved(x: 104, y: 695, time: 11)).isEmpty)
        #expect(g.handle(.up(time: 12)) == [.released])
        #expect(!g.isHolding)
        // And again.
        #expect(g.handle(.down(x: 100, y: 700, time: 20)) == [.touched])
    }

    @Test func aLateTimerDoesNotTurnAHoldIntoATap() {
        // The finger moved within the slop after the delay, before the timer got to run.
        #expect(run([.down(x: 0, y: 0, time: 1), .moved(x: 3, y: 1, time: 1.2), .up(time: 2)]) == [.touched, .began, .released])
    }

    @Test func aQuickTapOnlyAsksForTheHint() {
        #expect(run([.down(x: 0, y: 0, time: 1), .up(time: 1.08)]) == [.touched, .tapped])
        // The timer of a finished touch says nothing.
        #expect(run([.down(x: 0, y: 0, time: 1), .up(time: 1.08), .tick(time: 1.15)]) == [.touched, .tapped])
        // Small movement inside the slop is still a tap.
        #expect(run([.down(x: 0, y: 0, time: 1), .moved(x: 6, y: 0, time: 1.05), .up(time: 1.1)]) == [.touched, .tapped])
    }

    @Test func aSidewaysDragScrollsAndNeverStarts() {
        var g = VoiceHoldGesture()
        #expect(g.handle(.down(x: 100, y: 700, time: 1)) == [.touched])
        #expect(g.handle(.moved(x: 108, y: 700, time: 1.03)).isEmpty)
        #expect(g.handle(.moved(x: 111, y: 700, time: 1.06)) == [.abandoned])
        #expect(g.deadline == nil)
        // Whatever follows in this touch: no hold, even when the finger rests afterwards.
        #expect(g.handle(.tick(time: 1.15)).isEmpty)
        #expect(g.handle(.moved(x: 200, y: 700, time: 3)).isEmpty)
        #expect(g.handle(.moved(x: 100, y: 700, time: 5)).isEmpty)
        #expect(!g.isHolding)
        #expect(g.handle(.up(time: 6)).isEmpty)
        // The strip's scroll view usually cancels the key's touch instead.
        #expect(run([.down(x: 0, y: 0, time: 1), .cancelled]) == [.touched, .abandoned])
        #expect(run([.down(x: 0, y: 0, time: 1), .moved(x: 30, y: 0, time: 1.05), .cancelled]) == [.touched, .abandoned])
        // Any direction beyond the slop.
        #expect(run([.down(x: 0, y: 0, time: 1), .moved(x: -8, y: 8, time: 1.05)]) == [.touched, .abandoned])
    }

    @Test func slideAwayArmsTheCancelAndComingBackDisarmsIt() {
        var g = VoiceHoldGesture()
        _ = g.handle(.down(x: 100, y: 700, time: 1))
        _ = g.handle(.tick(time: 1.15))
        // Once holding, sideways movement is not a scroll any more.
        #expect(g.handle(.moved(x: 140, y: 700, time: 2)).isEmpty)
        #expect(g.handle(.moved(x: 100, y: 640, time: 2.1)).isEmpty)
        #expect(g.handle(.moved(x: 100, y: 639, time: 2.2)) == [.cancelArmed(true)])
        #expect(g.handle(.moved(x: 100, y: 600, time: 2.3)).isEmpty)
        // Hysteresis: back inside 60 pt is not enough, inside 48 pt is.
        #expect(g.handle(.moved(x: 100, y: 645, time: 2.4)).isEmpty)
        #expect(g.handle(.moved(x: 100, y: 652, time: 2.5)) == [.cancelArmed(false)])
        #expect(g.handle(.up(time: 3)) == [.released])

        // Lifted while armed: cancelled. Sideways counts as away, too.
        #expect(
            run([.down(x: 0, y: 0, time: 1), .tick(time: 1.2), .moved(x: 70, y: 0, time: 2), .up(time: 3)])
                == [.touched, .began, .cancelArmed(true), .cancelled])
    }

    @Test func aTouchTakenAwayWhileHoldingIsLost() {
        #expect(run([.down(x: 0, y: 0, time: 1), .tick(time: 1.2), .cancelled]) == [.touched, .began, .lost])
        // Nothing tracked: nothing to say.
        #expect(run([.cancelled, .up(time: 1), .tick(time: 2), .moved(x: 1, y: 1, time: 3)]).isEmpty)
        // A second touch-down without an end closes the first one.
        #expect(run([.down(x: 0, y: 0, time: 1), .tick(time: 1.2), .down(x: 0, y: 0, time: 5)]) == [.touched, .began, .lost, .touched])
    }
}

/// Push-to-talk through the voice machine.
@Suite struct VoiceHoldMachineTests {
    /// A machine that is listening because the mic key is held.
    private func held(language: VoiceLanguage = .en, mode: VoiceMode = .autoSend) -> VoiceMachine {
        var m = VoiceMachine()
        #expect(m.handle(.holdBegan(language: language, mode: mode, permissionKnown: true)) == [.requestPermission])
        #expect(m.handle(.permission(.granted)) == [.prepare(language)])
        #expect(m.handle(.assets(.installed, language: language)) == [.startCapture(language)])
        #expect(m.isHeld)
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        #expect(m.phase == .listening)
        #expect(m.isHeld)
        return m
    }

    @Test func holdSpeakReleaseSendsPerMode() {
        var plain = held(mode: .autoSend)
        _ = plain.handle(.recognized("git sta", isFinal: false))
        _ = plain.handle(.recognized("git status", isFinal: true))
        #expect(plain.handle(.holdEnded) == [.finishCapture, .cue(.stopped)])
        #expect(plain.phase == .finishing(.done))
        #expect(plain.handle(.captureEnded) == [.send(VoiceSendPlan(text: "git status ", enter: false))])
        #expect(plain.phase == .idle)
        #expect(!plain.isHeld)
        #expect(plain.transcript.isEmpty)

        var enter = held(language: .de, mode: .autoSendEnter)
        _ = enter.handle(.recognized("mach weiter", isFinal: false))
        #expect(enter.handle(.holdEnded) == [.finishCapture, .cue(.stopped)])
        // The last words arrive after the key is up.
        _ = enter.handle(.recognized("Mach weiter.", isFinal: true))
        #expect(enter.handle(.captureEnded) == [.send(VoiceSendPlan(text: "Mach weiter.", enter: true))])
        #expect(enter.phase == .idle)

        var review = held(mode: .review)
        _ = review.handle(.recognized("look first", isFinal: true))
        #expect(review.handle(.holdEnded) == [.finishCapture, .cue(.stopped)])
        #expect(review.handle(.captureEnded).isEmpty)
        #expect(review.phase == .review("look first"))
        #expect(!review.isHeld)
    }

    @Test func nothingHeardSendsNothing() {
        var m = held()
        #expect(m.handle(.holdEnded) == [.finishCapture, .cue(.stopped)])
        #expect(m.handle(.captureEnded) == [.notice(.nothingRecognized)])
        #expect(m.phase == .idle)
    }

    @Test func releasedBeforeTheMicrophoneOpened() {
        // While the permission is looked up.
        var early = VoiceMachine()
        _ = early.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        #expect(early.handle(.holdEnded).isEmpty)
        #expect(early.phase == .requestingPermission)
        #expect(!early.isHeld)
        #expect(early.handle(.permission(.granted)) == [.prepare(.en)])
        #expect(early.handle(.assets(.installed, language: .en)).isEmpty, "the microphone stays closed")
        #expect(early.phase == .idle)

        // While the model is checked.
        var checking = VoiceMachine()
        _ = checking.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        _ = checking.handle(.permission(.granted))
        #expect(checking.handle(.holdEnded).isEmpty)
        #expect(checking.handle(.assets(.installed, language: .en)).isEmpty)
        #expect(checking.phase == .idle)

        // While the recogniser starts: it is stopped again, nothing is said or shown.
        var starting = VoiceMachine()
        _ = starting.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        _ = starting.handle(.permission(.granted))
        _ = starting.handle(.assets(.installed, language: .en))
        #expect(starting.phase == .starting)
        #expect(starting.handle(.holdEnded) == [.abort])
        #expect(starting.phase == .idle)
        // A late answer of the stopped start changes nothing.
        #expect(starting.handle(.captureStarted).isEmpty)
        #expect(starting.phase == .idle)

        // The next hold works as usual.
        #expect(early.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true)) == [.requestPermission])
        _ = early.handle(.permission(.granted))
        #expect(early.handle(.assets(.installed, language: .en)) == [.startCapture(.en)])
    }

    @Test func slideToCancelDiscards() {
        var m = held()
        _ = m.handle(.recognized("never mind", isFinal: true))
        #expect(m.handle(.cancelPressed) == [.abort, .cue(.stopped)])
        #expect(m.phase == .idle)
        #expect(m.transcript.isEmpty)
        #expect(!m.isHeld)
        // The gesture reports nothing more for this touch; a stray end is harmless.
        #expect(m.handle(.holdEnded).isEmpty)
        #expect(m.handle(.holdLost).isEmpty)
        #expect(m.phase == .idle)
    }

    @Test func firstUsePermissionQuestionDoesNotRecord() {
        // The permission was never answered: the hold only brings up the question.
        var m = VoiceMachine()
        #expect(m.handle(.holdBegan(language: .de, mode: .autoSend, permissionKnown: false)) == [.requestPermission])
        #expect(!m.isHeld)
        // The system's question takes the touch away; or the finger lifts. Either way:
        #expect(m.handle(.holdLost).isEmpty)
        #expect(m.handle(.holdEnded).isEmpty)
        #expect(m.phase == .requestingPermission, "the question is not withdrawn")
        #expect(m.handle(.permission(.granted)) == [.prepare(.de)])
        #expect(m.handle(.assets(.installed, language: .de)).isEmpty)
        #expect(m.phase == .idle)

        var denied = VoiceMachine()
        _ = denied.handle(.holdBegan(language: .de, mode: .autoSend, permissionKnown: false))
        #expect(denied.handle(.permission(.microphoneDenied)) == [.presentFailure(.microphoneDenied)])
        #expect(denied.handle(.holdEnded).isEmpty)
        #expect(denied.phase == .failed(.microphoneDenied))

        // Known permission, but the question's alert of another kind took the touch during
        // the checks: the flow goes on, without recording.
        var lost = VoiceMachine()
        _ = lost.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        #expect(lost.handle(.holdLost).isEmpty)
        #expect(lost.handle(.permission(.granted)) == [.prepare(.en)])
        #expect(lost.handle(.assets(.installed, language: .en)).isEmpty)
        #expect(lost.phase == .idle)
    }

    @Test func firstUseModelDownloadRunsTheNormalFlow() {
        var m = VoiceMachine()
        _ = m.handle(.holdBegan(language: .de, mode: .autoSend, permissionKnown: true))
        _ = m.handle(.permission(.granted))
        #expect(m.handle(.assets(.needsDownload, language: .de)) == [.promptDownload(.de)])
        #expect(m.phase == .confirmingDownload)
        #expect(!m.isHeld, "nothing records after a prompt")
        // Letting go of the key does not answer the question.
        #expect(m.handle(.holdEnded).isEmpty)
        #expect(m.phase == .confirmingDownload)
        #expect(m.handle(.downloadConfirmed) == [.startDownload(.de)])
        #expect(m.handle(.downloadProgress(0.5)).isEmpty)
        #expect(m.handle(.downloadFinished) == [.notice(.modelInstalled(.de))])
        #expect(m.phase == .idle)
        #expect(VoiceNotice.modelInstalled(.de).text == "German speech model installed. Use the mic key to dictate.")

        // Still held when the question came up and released while it downloads: the same.
        var held = VoiceMachine()
        _ = held.handle(.holdBegan(language: .de, mode: .autoSend, permissionKnown: true))
        _ = held.handle(.permission(.granted))
        _ = held.handle(.assets(.needsDownload, language: .de))
        _ = held.handle(.downloadConfirmed)
        #expect(held.handle(.holdEnded).isEmpty)
        #expect(held.phase == .downloading(fraction: 0))
    }

    @Test func interruptionDuringAHoldGoesToReviewWhateverTheMode() {
        for interruption in [VoiceInterruption.audioSession, .routeChange, .appBackgrounded, .appLocked] {
            var m = held(mode: .autoSendEnter)
            _ = m.handle(.recognized("rm -rf build", isFinal: false))
            #expect(
                m.handle(.interrupted(interruption)) == [.abort, .cue(.stopped), .notice(.interrupted(interruption))],
                "\(interruption)")
            #expect(m.phase == .review("rm -rf build"), "\(interruption)")
            #expect(!m.isHeld)
            // The finger lifts afterwards: nothing is sent.
            #expect(m.handle(.holdEnded).isEmpty)
            #expect(m.handle(.holdLost).isEmpty)
            #expect(m.phase == .review("rm -rf build"))
        }
        // Nothing heard: back to idle.
        var silent = held()
        #expect(silent.handle(.interrupted(.appBackgrounded)) == [.abort, .cue(.stopped), .notice(.interrupted(.appBackgrounded))])
        #expect(silent.phase == .idle)
        // A session switch drops it, as always.
        var switched = held()
        _ = switched.handle(.recognized("x", isFinal: true))
        #expect(switched.handle(.interrupted(.sessionSwitched)) == [.abort, .cue(.stopped)])
        #expect(switched.phase == .idle)
    }

    @Test func aTouchTakenAwayWhileListeningIsAnInterruption() {
        var m = held(mode: .autoSend)
        _ = m.handle(.recognized("half a sentence", isFinal: false))
        #expect(m.handle(.holdLost) == [.abort, .cue(.stopped), .notice(.interrupted(.touchLost))])
        #expect(m.phase == .review("half a sentence"), "not sent unseen")
        #expect(!VoiceInterruption.touchLost.discardsTranscript)
        #expect(VoiceNotice.interrupted(.touchLost).text == "Voice input stopped.")

        var starting = VoiceMachine()
        _ = starting.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        _ = starting.handle(.permission(.granted))
        _ = starting.handle(.assets(.installed, language: .en))
        #expect(starting.handle(.holdLost) == [.abort])
        #expect(starting.phase == .idle)
    }

    @Test func aHoldDoesNotDisturbWhatIsRunning() {
        // A dictation started by a tap (a gesture's voice action): a hold is not part of it.
        var tapped = VoiceMachine()
        _ = tapped.handle(.micPressed(language: .en, mode: .autoSend))
        _ = tapped.handle(.permission(.granted))
        _ = tapped.handle(.assets(.installed, language: .en))
        _ = tapped.handle(.captureStarted)
        #expect(!tapped.isHeld)
        #expect(tapped.handle(.holdBegan(language: .de, mode: .review, permissionKnown: true)).isEmpty)
        #expect(tapped.handle(.holdEnded).isEmpty)
        #expect(tapped.handle(.holdLost).isEmpty)
        #expect(tapped.phase == .listening)
        #expect(tapped.language == .en)

        // The review field is open.
        var review = held(mode: .review)
        _ = review.handle(.recognized("text", isFinal: true))
        _ = review.handle(.holdEnded)
        _ = review.handle(.captureEnded)
        #expect(review.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true)) == [.notice(.reviewOpen)])
        #expect(review.handle(.holdEnded).isEmpty)
        #expect(review.phase == .review("text"))

        // Done (the panel) while the key is held ends it; the release then says nothing.
        var done = held()
        _ = done.handle(.recognized("ok", isFinal: true))
        #expect(done.handle(.donePressed) == [.finishCapture, .cue(.stopped)])
        #expect(done.handle(.holdEnded).isEmpty)
        #expect(done.handle(.captureEnded) == [.send(VoiceSendPlan(text: "ok ", enter: false))])
    }

    @Test func languageSwitchWhileHeld() {
        var m = held(language: .en, mode: .autoSend)
        _ = m.handle(.recognized("first part", isFinal: true))
        #expect(m.handle(.languageToggle(profileLanguage: .en)) == [.persistLanguage(.de), .finishCapture])
        // Still held: the recogniser restarts in German.
        #expect(m.handle(.captureEnded) == [.prepare(.de)])
        #expect(m.handle(.assets(.installed, language: .de)) == [.startCapture(.de)])
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        _ = m.handle(.recognized("zweiter Teil", isFinal: true))
        #expect(m.handle(.holdEnded) == [.finishCapture, .cue(.stopped)])
        #expect(m.handle(.captureEnded) == [.send(VoiceSendPlan(text: "first part zweiter Teil ", enter: false))])

        // Released while the switch is under way: what was said is sent, not dropped.
        var during = held(language: .en, mode: .autoSend)
        _ = during.handle(.recognized("first part", isFinal: true))
        _ = during.handle(.languageToggle(profileLanguage: .en))
        #expect(during.handle(.holdEnded) == [.cue(.stopped)])
        #expect(during.phase == .finishing(.done))
        #expect(during.handle(.captureEnded) == [.send(VoiceSendPlan(text: "first part ", enter: false))])

        var checking = held(language: .en, mode: .autoSend)
        _ = checking.handle(.recognized("first part", isFinal: true))
        _ = checking.handle(.languageToggle(profileLanguage: .en))
        _ = checking.handle(.captureEnded)
        #expect(checking.phase == .checkingAssets)
        #expect(checking.handle(.holdEnded).isEmpty)
        #expect(checking.handle(.assets(.installed, language: .de)) == [.send(VoiceSendPlan(text: "first part ", enter: false))])
        #expect(checking.phase == .idle)
    }

    @Test func toggleModeIsUnchangedByTheHoldState() {
        // A hold that never recorded leaves nothing behind for the next tap-started dictation.
        var m = VoiceMachine()
        _ = m.handle(.holdBegan(language: .en, mode: .autoSend, permissionKnown: true))
        _ = m.handle(.holdEnded)
        _ = m.handle(.permission(.granted))
        _ = m.handle(.assets(.installed, language: .en))
        #expect(m.phase == .idle)
        #expect(m.handle(.micPressed(language: .en, mode: .autoSend)) == [.requestPermission])
        #expect(m.handle(.permission(.granted)) == [.prepare(.en)])
        #expect(m.handle(.assets(.installed, language: .en)) == [.startCapture(.en)])
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        _ = m.handle(.recognized("hello", isFinal: true))
        #expect(m.handle(.holdEnded).isEmpty)
        #expect(m.handle(.micPressed(language: .en, mode: .autoSend)) == [.finishCapture, .cue(.stopped)])
        #expect(m.handle(.captureEnded) == [.send(VoiceSendPlan(text: "hello ", enter: false))])
    }

    /// What a hold sends goes out like every dictation: as a confirmed paste.
    @Test func sendPathIsTheSame() throws {
        var m = held(mode: .autoSendEnter)
        _ = m.handle(.recognized("line one\nline two", isFinal: true))
        _ = m.handle(.holdEnded)
        let effects = m.handle(.captureEnded)
        guard case .send(let plan)? = effects.first else {
            Issue.record("no send")
            return
        }
        #expect(plan == VoiceSendPlan.automatic(transcript: "line one\nline two", mode: .autoSendEnter))

        let engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
        let controller = InputController(encoder: engine)
        func text(_ effects: [InputEffect]) -> String {
            var bytes: [UInt8] = []
            for case .send(let chunk) in effects { bytes += chunk }
            return String(decoding: bytes, as: UTF8.self)
        }
        // No bracketed paste: one line, then Enter as its own write.
        let plain = VoiceSend.effects(for: plan, with: controller)
        #expect(text(plain) == "line one line two\r")
        #expect(plain.contains(.delay(VoiceSend.enterDelay)))
        // Bracketed paste on (Claude Code): inside the markers.
        engine.feed("\u{1b}[?2004h")
        #expect(text(VoiceSend.effects(for: plan, with: controller)).hasPrefix("\u{1b}[200~line one"))
    }

    @Test func micKeyHint() {
        #expect(KeyBarAccessibility.micHint(pushToTalk: false) == "Starts or stops voice input")
        let hint = KeyBarAccessibility.micHint(pushToTalk: true)
        #expect(hint.contains("Hold to talk"))
        #expect(hint.contains("VoiceOver: double tap to start"))
        #expect(KeyBarAccessibility.describe(.voice, visibleLabel: "Mic").hint == "Starts or stops voice input")
    }
}
