import MoshammerConfig
import Testing

@testable import SessionKit

@Suite struct VoiceMachineTests {
    private let nonDiscarding: [VoiceInterruption] = [.audioSession, .routeChange, .appBackgrounded, .appLocked]
    private let discarding: [VoiceInterruption] = [.sessionSwitched, .sessionClosed]

    /// A machine that is listening.
    private func listening(language: VoiceLanguage = .en, mode: VoiceMode = .review) -> VoiceMachine {
        var m = VoiceMachine()
        #expect(m.handle(.micPressed(language: language, mode: mode)) == [.requestPermission])
        #expect(m.handle(.permission(.granted)) == [.prepare(language)])
        #expect(m.handle(.assets(.installed, language: language)) == [.startCapture(language)])
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        #expect(m.phase == .listening)
        return m
    }

    // MARK: Happy paths

    @Test func reviewMode() {
        var m = VoiceMachine()
        #expect(m.phase == .idle)
        #expect(m.handle(.micPressed(language: .de, mode: .review)) == [.requestPermission])
        #expect(m.phase == .requestingPermission)
        #expect(m.language == .de)
        #expect(m.handle(.permission(.granted)) == [.prepare(.de)])
        #expect(m.phase == .checkingAssets)
        #expect(m.handle(.assets(.installed, language: .de)) == [.startCapture(.de)])
        #expect(m.phase == .starting)
        #expect(m.phase.isCapturing)
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        #expect(m.phase == .listening)

        #expect(m.handle(.recognized("Bitte", isFinal: false)).isEmpty)
        #expect(m.handle(.recognized("Bitte erkläre", isFinal: false)).isEmpty)
        #expect(m.transcript.displayVolatile == "Bitte erkläre")
        #expect(m.handle(.recognized("Bitte erkläre den Code.", isFinal: true)).isEmpty)
        #expect(m.handle(.recognized("Und dann", isFinal: false)).isEmpty)

        #expect(m.handle(.donePressed) == [.finishCapture, .cue(.stopped)])
        #expect(m.phase == .finishing(.done))
        // The recogniser finalises the rest after the microphone stopped.
        #expect(m.handle(.recognized("Und dann teste ihn.", isFinal: true)).isEmpty)
        #expect(m.handle(.captureEnded).isEmpty)
        #expect(m.phase == .review("Bitte erkläre den Code. Und dann teste ihn."))

        #expect(
            m.handle(.reviewSend("Bitte erkläre den Code.\nUnd dann teste ihn gründlich. ", enter: true))
                == [.send(VoiceSendPlan(text: "Bitte erkläre den Code.\nUnd dann teste ihn gründlich.", enter: true))])
        #expect(m.phase == .idle)
        #expect(m.transcript.isEmpty)
    }

    @Test func micKeyAgainMeansDone() {
        var m = listening()
        _ = m.handle(.recognized("hello", isFinal: true))
        #expect(m.handle(.micPressed(language: .de, mode: .autoSend)) == [.finishCapture, .cue(.stopped)])
        #expect(m.language == .en, "settings of the running dictation are not replaced")
        #expect(m.mode == .review)
        _ = m.handle(.captureEnded)
        #expect(m.phase == .review("hello"))
    }

    @Test func autoSendModes() {
        var plain = listening(mode: .autoSend)
        _ = plain.handle(.recognized("git status", isFinal: true))
        _ = plain.handle(.donePressed)
        #expect(plain.handle(.captureEnded) == [.send(VoiceSendPlan(text: "git status ", enter: false))])
        #expect(plain.phase == .idle)

        var enter = listening(mode: .autoSendEnter)
        _ = enter.handle(.recognized("run the tests", isFinal: false))
        _ = enter.handle(.donePressed)
        // No final result arrived (time-out): the tentative words are what was said.
        #expect(enter.handle(.captureEnded) == [.send(VoiceSendPlan(text: "run the tests", enter: true))])
        #expect(enter.phase == .idle)
        #expect(enter.transcript.isEmpty)
    }

    @Test func nothingRecognized() {
        for mode in VoiceMode.allCases {
            var m = listening(mode: mode)
            _ = m.handle(.donePressed)
            #expect(m.handle(.captureEnded) == [.notice(.nothingRecognized)], "never a bare Enter")
            #expect(m.phase == .idle)
        }
    }

    @Test func reviewCancelAndEmptySend() {
        var m = listening()
        _ = m.handle(.recognized("x", isFinal: true))
        _ = m.handle(.donePressed)
        _ = m.handle(.captureEnded)
        #expect(m.handle(.micPressed(language: .en, mode: .review)) == [.notice(.reviewOpen)])
        #expect(m.handle(.reviewSend("  \n", enter: true)).isEmpty, "everything deleted: nothing is sent")
        #expect(m.phase == .idle)

        var n = listening()
        _ = n.handle(.recognized("x", isFinal: true))
        _ = n.handle(.donePressed)
        _ = n.handle(.captureEnded)
        #expect(n.handle(.reviewCancel).isEmpty)
        #expect(n.phase == .idle)
        #expect(n.transcript.isEmpty)
    }

    @Test func aNewDictationStartsEmpty() {
        var m = listening(mode: .autoSend)
        _ = m.handle(.recognized("one", isFinal: true))
        _ = m.handle(.donePressed)
        _ = m.handle(.captureEnded)
        _ = m.handle(.micPressed(language: .en, mode: .autoSend))
        #expect(m.transcript.isEmpty)
    }

    // MARK: Permissions

    @Test func deniedPermissions() {
        var m = VoiceMachine()
        _ = m.handle(.micPressed(language: .en, mode: .review))
        #expect(m.handle(.permission(.microphoneDenied)) == [.presentFailure(.microphoneDenied)])
        #expect(m.phase == .failed(.microphoneDenied))
        #expect(VoiceFailure.microphoneDenied.offersSettings)
        // Nothing else happens while the alert is up.
        #expect(m.handle(.micPressed(language: .en, mode: .review)).isEmpty)
        #expect(m.handle(.permission(.granted)).isEmpty)
        #expect(m.handle(.failureDismissed).isEmpty)
        #expect(m.phase == .idle)

        _ = m.handle(.micPressed(language: .en, mode: .review))
        #expect(m.handle(.permission(.speechRecognitionDenied)) == [.presentFailure(.speechRecognitionDenied)])
        #expect(VoiceFailure.speechRecognitionDenied.offersSettings)
    }

    @Test func cancelWhileThePermissionPromptIsUp() {
        var m = VoiceMachine()
        _ = m.handle(.micPressed(language: .en, mode: .review))
        #expect(m.handle(.cancelPressed) == [.abort])
        #expect(m.phase == .idle)
        #expect(m.handle(.permission(.granted)).isEmpty, "a late answer starts nothing")
        #expect(m.phase == .idle)
    }

    // MARK: Assets

    @Test func assetFailures() {
        let cases: [(VoiceAssetStatus, VoiceFailure)] = [
            (.unsupportedLanguage, .unsupportedLanguage(.de)),
            (.unavailableOnDevice, .unavailableOnDevice),
            (.failed(detail: "boom"), .captureFailed(detail: "boom")),
        ]
        for (status, failure) in cases {
            var m = VoiceMachine()
            _ = m.handle(.micPressed(language: .de, mode: .review))
            _ = m.handle(.permission(.granted))
            #expect(m.handle(.assets(status, language: .de)) == [.presentFailure(failure)])
            #expect(m.phase == .failed(failure))
            #expect(!failure.offersSettings)
            #expect(!failure.title.isEmpty && !failure.message.isEmpty)
            #expect(m.handle(.failureDismissed).isEmpty)
            #expect(m.phase == .idle)
        }
    }

    @Test func downloadFlow() {
        var m = VoiceMachine()
        _ = m.handle(.micPressed(language: .de, mode: .autoSendEnter))
        _ = m.handle(.permission(.granted))
        #expect(m.handle(.assets(.needsDownload, language: .de)) == [.promptDownload(.de)])
        #expect(m.phase == .confirmingDownload)
        #expect(m.handle(.downloadConfirmed) == [.startDownload(.de)])
        #expect(m.phase == .downloading(fraction: 0))
        #expect(m.handle(.downloadProgress(0.4)).isEmpty)
        #expect(m.phase == .downloading(fraction: 0.4))
        #expect(m.handle(.downloadProgress(7)).isEmpty)
        #expect(m.phase == .downloading(fraction: 1))
        // The microphone does not open by itself after a download.
        #expect(m.handle(.downloadFinished) == [.notice(.modelInstalled(.de))])
        #expect(m.phase == .idle)
    }

    @Test func downloadDeclinedCancelledAndFailed() {
        func downloading() -> VoiceMachine {
            var m = VoiceMachine()
            _ = m.handle(.micPressed(language: .de, mode: .review))
            _ = m.handle(.permission(.granted))
            _ = m.handle(.assets(.needsDownload, language: .de))
            return m
        }
        var declined = downloading()
        #expect(declined.handle(.downloadDeclined) == [.abort])
        #expect(declined.phase == .idle)

        var cancelled = downloading()
        _ = cancelled.handle(.downloadConfirmed)
        #expect(cancelled.handle(.cancelPressed) == [.abort])
        #expect(cancelled.phase == .idle)
        #expect(cancelled.handle(.downloadFinished).isEmpty, "late")

        var failed = downloading()
        _ = failed.handle(.downloadConfirmed)
        #expect(failed.handle(.downloadFailed(detail: "offline")) == [.presentFailure(.downloadFailed(detail: "offline"))])
        #expect(failed.phase == .failed(.downloadFailed(detail: "offline")))
    }

    @Test func aDownloadSurvivesBackgroundAndLockButNotASessionSwitch() {
        for interruption in nonDiscarding {
            var m = VoiceMachine()
            _ = m.handle(.micPressed(language: .de, mode: .review))
            _ = m.handle(.permission(.granted))
            _ = m.handle(.assets(.needsDownload, language: .de))
            _ = m.handle(.downloadConfirmed)
            #expect(m.handle(.interrupted(interruption)).isEmpty)
            #expect(m.phase == .downloading(fraction: 0))
        }
        for interruption in discarding {
            var m = VoiceMachine()
            _ = m.handle(.micPressed(language: .de, mode: .review))
            _ = m.handle(.permission(.granted))
            _ = m.handle(.assets(.needsDownload, language: .de))
            _ = m.handle(.downloadConfirmed)
            #expect(m.handle(.interrupted(interruption)) == [.abort])
            #expect(m.phase == .idle)
        }
    }

    @Test func staleAssetAnswersAreIgnored() {
        var m = VoiceMachine()
        _ = m.handle(.micPressed(language: .en, mode: .review))
        _ = m.handle(.permission(.granted))
        #expect(m.handle(.languageToggle(profileLanguage: .en)) == [.persistLanguage(.de), .prepare(.de)])
        #expect(m.handle(.assets(.installed, language: .en)).isEmpty, "the answer for the old language")
        #expect(m.phase == .checkingAssets)
        #expect(m.handle(.assets(.installed, language: .de)) == [.startCapture(.de)])
    }

    // MARK: Capture errors

    @Test func captureFailsToStart() {
        var m = VoiceMachine()
        _ = m.handle(.micPressed(language: .en, mode: .review))
        _ = m.handle(.permission(.granted))
        _ = m.handle(.assets(.installed, language: .en))
        #expect(
            m.handle(.captureFailed(detail: "no input")) == [.abort, .presentFailure(.captureFailed(detail: "no input"))])
        #expect(m.phase == .failed(.captureFailed(detail: "no input")))
        #expect(m.handle(.captureStarted).isEmpty, "late")
        _ = m.handle(.failureDismissed)
        #expect(m.phase == .idle)
    }

    @Test func recogniserFailsWhileListening() {
        var empty = listening(mode: .autoSendEnter)
        #expect(
            empty.handle(.captureFailed(detail: "x"))
                == [.abort, .cue(.stopped), .presentFailure(.captureFailed(detail: "x"))])
        #expect(empty.phase == .failed(.captureFailed(detail: "x")))

        // With text, nothing is lost and nothing is sent unseen, whatever the mode.
        var withText = listening(mode: .autoSendEnter)
        _ = withText.handle(.recognized("deploy to", isFinal: true))
        _ = withText.handle(.recognized("production", isFinal: false))
        #expect(withText.handle(.captureFailed(detail: "x")) == [.abort, .cue(.stopped), .notice(.stoppedEarly)])
        #expect(withText.phase == .review("deploy to production"))
    }

    @Test func recogniserEndsByItselfWhileListening() {
        var empty = listening()
        #expect(empty.handle(.captureEnded) == [.abort, .cue(.stopped), .notice(.nothingRecognized)])
        #expect(empty.phase == .idle)

        var withText = listening(mode: .autoSend)
        _ = withText.handle(.recognized("hello", isFinal: false))
        #expect(withText.handle(.captureEnded) == [.abort, .cue(.stopped), .notice(.stoppedEarly)])
        #expect(withText.phase == .review("hello"))
    }

    @Test func recogniserFailsWhileFinishing() {
        var withText = listening(mode: .autoSendEnter)
        _ = withText.handle(.recognized("rm minus rf", isFinal: false))
        _ = withText.handle(.donePressed)
        #expect(withText.handle(.captureFailed(detail: "x")) == [.abort, .notice(.stoppedEarly)])
        #expect(withText.phase == .review("rm minus rf"), "auto-send does not send a possibly cut-off text")

        var empty = listening(mode: .autoSendEnter)
        _ = empty.handle(.donePressed)
        #expect(empty.handle(.captureFailed(detail: "x")) == [.abort, .notice(.nothingRecognized)])
        #expect(empty.phase == .idle)
    }

    // MARK: Cancel

    @Test func cancelDropsEverythingInEveryPhase() {
        var idle = VoiceMachine()
        #expect(idle.handle(.cancelPressed).isEmpty)

        var m = listening(mode: .autoSendEnter)
        _ = m.handle(.recognized("secret", isFinal: true))
        #expect(m.handle(.cancelPressed) == [.abort, .cue(.stopped)])
        #expect(m.phase == .idle)
        #expect(m.transcript.isEmpty)
        #expect(m.handle(.recognized("late", isFinal: true)).isEmpty)
        #expect(m.handle(.captureEnded).isEmpty, "nothing is sent after Cancel")
        #expect(m.transcript.isEmpty)

        var finishing = listening(mode: .autoSendEnter)
        _ = finishing.handle(.recognized("secret", isFinal: true))
        _ = finishing.handle(.donePressed)
        #expect(finishing.handle(.cancelPressed) == [.abort])
        #expect(finishing.handle(.captureEnded).isEmpty)
        #expect(finishing.phase == .idle)

        var starting = VoiceMachine()
        _ = starting.handle(.micPressed(language: .en, mode: .review))
        _ = starting.handle(.permission(.granted))
        _ = starting.handle(.assets(.installed, language: .en))
        #expect(starting.handle(.cancelPressed) == [.abort])
        #expect(starting.handle(.captureStarted).isEmpty)
        #expect(starting.phase == .idle)

        var review = listening()
        _ = review.handle(.recognized("x", isFinal: true))
        _ = review.handle(.donePressed)
        _ = review.handle(.captureEnded)
        #expect(review.handle(.cancelPressed).isEmpty)
        #expect(review.phase == .idle)

        var failed = VoiceMachine()
        _ = failed.handle(.micPressed(language: .en, mode: .review))
        _ = failed.handle(.permission(.microphoneDenied))
        #expect(failed.handle(.cancelPressed) == [.abort])
        #expect(failed.phase == .idle)
    }

    // MARK: Interruptions

    @Test func interruptionWhileListeningKeepsThePartialTranscriptForReview() {
        for interruption in nonDiscarding {
            // Even in an auto-send mode nothing is sent after an interruption.
            for mode in VoiceMode.allCases {
                var m = listening(mode: mode)
                _ = m.handle(.recognized("First sentence.", isFinal: true))
                _ = m.handle(.recognized("second sen", isFinal: false))
                #expect(
                    m.handle(.interrupted(interruption))
                        == [.abort, .cue(.stopped), .notice(.interrupted(interruption))])
                #expect(m.phase == .review("First sentence. second sen"))
                // The review field stays through further interruptions.
                #expect(m.handle(.interrupted(.appBackgrounded)).isEmpty)
                #expect(m.handle(.interrupted(.appLocked)).isEmpty)
                #expect(m.phase == .review("First sentence. second sen"))
            }
        }
    }

    @Test func interruptionWithNothingHeardReturnsToIdle() {
        for interruption in nonDiscarding {
            var m = listening()
            #expect(
                m.handle(.interrupted(interruption)) == [.abort, .cue(.stopped), .notice(.interrupted(interruption))])
            #expect(m.phase == .idle)
            #expect(!VoiceNotice.interrupted(interruption).text.isEmpty)
        }
    }

    @Test func interruptionWhileFinishing() {
        for interruption in nonDiscarding {
            var m = listening(mode: .autoSendEnter)
            _ = m.handle(.recognized("almost", isFinal: false))
            _ = m.handle(.donePressed)
            #expect(m.handle(.interrupted(interruption)) == [.abort, .notice(.interrupted(interruption))])
            #expect(m.phase == .review("almost"))
            #expect(m.handle(.captureEnded).isEmpty, "late")
            #expect(m.phase == .review("almost"))
        }
    }

    @Test func interruptionBeforeListening() {
        for interruption in nonDiscarding {
            var permission = VoiceMachine()
            _ = permission.handle(.micPressed(language: .en, mode: .review))
            #expect(permission.handle(.interrupted(interruption)) == [.abort])
            #expect(permission.phase == .idle)

            var checking = permission
            _ = checking.handle(.micPressed(language: .en, mode: .review))
            _ = checking.handle(.permission(.granted))
            #expect(checking.handle(.interrupted(interruption)) == [.abort])
            #expect(checking.phase == .idle)

            var prompt = VoiceMachine()
            _ = prompt.handle(.micPressed(language: .en, mode: .review))
            _ = prompt.handle(.permission(.granted))
            _ = prompt.handle(.assets(.needsDownload, language: .en))
            #expect(prompt.handle(.interrupted(interruption)) == [.abort], "the prompt is taken down")
            #expect(prompt.phase == .idle)

            var starting = VoiceMachine()
            _ = starting.handle(.micPressed(language: .en, mode: .review))
            _ = starting.handle(.permission(.granted))
            _ = starting.handle(.assets(.installed, language: .en))
            #expect(starting.handle(.interrupted(interruption)) == [.abort])
            #expect(starting.phase == .idle)
            #expect(starting.handle(.captureStarted).isEmpty)

            var failed = VoiceMachine()
            _ = failed.handle(.micPressed(language: .en, mode: .review))
            _ = failed.handle(.permission(.microphoneDenied))
            #expect(failed.handle(.interrupted(interruption)) == [.abort], "the alert is taken down")
            #expect(failed.phase == .idle)

            var idle = VoiceMachine()
            #expect(idle.handle(.interrupted(interruption)).isEmpty)
        }
    }

    @Test func sessionSwitchOrCloseDropsEverything() {
        for interruption in discarding {
            var m = listening(mode: .autoSendEnter)
            _ = m.handle(.recognized("for the other session", isFinal: true))
            #expect(m.handle(.interrupted(interruption)) == [.abort, .cue(.stopped)])
            #expect(m.phase == .idle)
            #expect(m.transcript.isEmpty)

            var review = listening()
            _ = review.handle(.recognized("x", isFinal: true))
            _ = review.handle(.donePressed)
            _ = review.handle(.captureEnded)
            #expect(review.handle(.interrupted(interruption)).isEmpty)
            #expect(review.phase == .idle, "the review field belongs to the session that is gone")

            var idle = VoiceMachine()
            #expect(idle.handle(.interrupted(interruption)).isEmpty)
        }
    }

    // MARK: Language

    @Test func toggleWhileIdleOnlySavesAndSays() {
        var m = VoiceMachine()
        #expect(m.handle(.languageToggle(profileLanguage: .en)) == [.persistLanguage(.de), .notice(.languageChanged(.de))])
        #expect(m.handle(.languageToggle(profileLanguage: .de)) == [.persistLanguage(.en), .notice(.languageChanged(.en))])
        #expect(m.phase == .idle)
        #expect(VoiceNotice.languageChanged(.de).text == "Voice language: Deutsch")
    }

    @Test func switchWhileListeningRestartsTheRecogniserAndKeepsTheText() {
        var m = listening(language: .en, mode: .autoSend)
        _ = m.handle(.recognized("Please explain", isFinal: true))
        _ = m.handle(.recognized("this fun", isFinal: false))
        #expect(m.handle(.languageToggle(profileLanguage: .en)) == [.persistLanguage(.de), .finishCapture])
        #expect(m.phase == .finishing(.languageSwitch))
        #expect(m.language == .de)
        // The old recogniser finalises its last phrase…
        _ = m.handle(.recognized("this function", isFinal: true))
        #expect(m.handle(.captureEnded) == [.prepare(.de)])
        #expect(m.phase == .checkingAssets)
        #expect(m.transcript.text == "Please explain this function")
        // …and the new one continues the same transcript.
        #expect(m.handle(.assets(.installed, language: .de)) == [.startCapture(.de)])
        #expect(m.handle(.captureStarted) == [.cue(.started)])
        _ = m.handle(.recognized("und schreibe einen Test", isFinal: true))
        _ = m.handle(.donePressed)
        #expect(
            m.handle(.captureEnded)
                == [.send(VoiceSendPlan(text: "Please explain this function und schreibe einen Test ", enter: false))])
    }

    @Test func switchWithoutAFinalResultKeepsTheTentativeWords() {
        var m = listening()
        _ = m.handle(.recognized("half a sent", isFinal: false))
        _ = m.handle(.languageToggle(profileLanguage: .en))
        #expect(m.handle(.captureEnded) == [.prepare(.de)])
        #expect(m.transcript.text == "half a sent")
        #expect(m.transcript.displayVolatile == "")
    }

    @Test func switchBackAndDoneDuringTheSwitch() {
        var m = listening()
        _ = m.handle(.recognized("one", isFinal: true))
        _ = m.handle(.languageToggle(profileLanguage: .en))
        #expect(m.handle(.languageToggle(profileLanguage: .de)) == [.persistLanguage(.en)])
        #expect(m.language == .en)
        #expect(m.phase == .finishing(.languageSwitch))
        // Done while the old recogniser winds down: no restart.
        #expect(m.handle(.donePressed) == [.cue(.stopped)])
        #expect(m.phase == .finishing(.done))
        #expect(m.handle(.donePressed).isEmpty)
        _ = m.handle(.captureEnded)
        #expect(m.phase == .review("one"))
    }

    @Test func theNewLanguageNeedsADownloadMidDictation() {
        var m = listening(mode: .autoSendEnter)
        _ = m.handle(.recognized("keep me", isFinal: true))
        _ = m.handle(.languageToggle(profileLanguage: .en))
        _ = m.handle(.captureEnded)
        #expect(m.handle(.assets(.needsDownload, language: .de)) == [.promptDownload(.de)])
        // Declined: what was said so far is not lost, and not sent unseen.
        var declined = m
        #expect(declined.handle(.downloadDeclined) == [.abort])
        #expect(declined.phase == .review("keep me"))
        // Downloaded: likewise.
        _ = m.handle(.downloadConfirmed)
        #expect(m.handle(.downloadFinished) == [.notice(.modelInstalled(.de))])
        #expect(m.phase == .review("keep me"))
    }

    @Test func theNewLanguageIsUnsupportedMidDictation() {
        var m = listening()
        _ = m.handle(.recognized("keep me", isFinal: true))
        _ = m.handle(.languageToggle(profileLanguage: .en))
        _ = m.handle(.captureEnded)
        #expect(m.handle(.assets(.unsupportedLanguage, language: .de)) == [.presentFailure(.unsupportedLanguage(.de))])
        #expect(m.handle(.failureDismissed).isEmpty)
        #expect(m.phase == .review("keep me"))
    }

    @Test func switchFailsToFinalise() {
        var m = listening()
        _ = m.handle(.recognized("so far", isFinal: false))
        _ = m.handle(.languageToggle(profileLanguage: .en))
        #expect(m.handle(.captureFailed(detail: "x")) == [.abort, .prepare(.de)])
        #expect(m.transcript.text == "so far")
    }

    @Test func toggleInOtherPhases() {
        var permission = VoiceMachine()
        _ = permission.handle(.micPressed(language: .en, mode: .review))
        #expect(permission.handle(.languageToggle(profileLanguage: .en)) == [.persistLanguage(.de)])
        #expect(permission.handle(.permission(.granted)) == [.prepare(.de)])

        var starting = VoiceMachine()
        _ = starting.handle(.micPressed(language: .en, mode: .review))
        _ = starting.handle(.permission(.granted))
        _ = starting.handle(.assets(.installed, language: .en))
        #expect(starting.handle(.languageToggle(profileLanguage: .en)) == [.abort, .persistLanguage(.de), .prepare(.de)])
        #expect(starting.phase == .checkingAssets)

        var downloading = VoiceMachine()
        _ = downloading.handle(.micPressed(language: .en, mode: .review))
        _ = downloading.handle(.permission(.granted))
        _ = downloading.handle(.assets(.needsDownload, language: .en))
        #expect(downloading.handle(.languageToggle(profileLanguage: .en)).isEmpty, "the prompt is modal")
        _ = downloading.handle(.downloadConfirmed)
        #expect(
            downloading.handle(.languageToggle(profileLanguage: .en)) == [.abort, .persistLanguage(.de), .prepare(.de)])
        #expect(downloading.phase == .checkingAssets)

        var review = listening()
        _ = review.handle(.recognized("x", isFinal: true))
        _ = review.handle(.donePressed)
        _ = review.handle(.captureEnded)
        #expect(
            review.handle(.languageToggle(profileLanguage: .en))
                == [.persistLanguage(.de), .notice(.languageChanged(.de))])
        #expect(review.phase == .review("x"))
    }

    // MARK: Out-of-place events

    @Test func eventsThatDoNotBelongAreIgnored() {
        let stray: [VoiceEvent] = [
            .donePressed, .permission(.granted), .assets(.installed, language: .en), .downloadConfirmed,
            .downloadDeclined, .downloadProgress(0.5), .downloadFinished, .downloadFailed(detail: "x"),
            .captureStarted, .captureFailed(detail: "x"), .recognized("x", isFinal: true), .captureEnded,
            .reviewSend("x", enter: true), .reviewCancel, .failureDismissed,
        ]
        for event in stray {
            var m = VoiceMachine()
            #expect(m.handle(event).isEmpty, "\(event)")
            #expect(m.phase == .idle, "\(event)")
            #expect(m.transcript.isEmpty, "\(event)")
        }
        // Review: only its own events and Cancel do something.
        for event in stray where event != .reviewSend("x", enter: true) && event != .reviewCancel {
            var m = listening()
            _ = m.handle(.recognized("kept", isFinal: true))
            _ = m.handle(.donePressed)
            _ = m.handle(.captureEnded)
            #expect(m.handle(event).isEmpty, "\(event)")
            #expect(m.phase == .review("kept"), "\(event)")
        }
    }
}
