import MoshammerConfig

/// Where a dictation stands.
public enum VoicePhase: Hashable, Sendable {
    case idle
    /// Waiting for the microphone permission answer.
    case requestingPermission
    /// Asking the system whether the language can be recognised on this device and
    /// whether its model is installed.
    case checkingAssets
    /// "Download the German speech model?" is on screen.
    case confirmingDownload
    /// The model is downloading; `fraction` is 0…1.
    case downloading(fraction: Double)
    /// The audio engine and the recogniser are starting.
    case starting
    case listening
    /// Audio has stopped; the last final results are awaited.
    case finishing(VoiceFinishReason)
    /// The transcript is in the editable review field.
    case review(String)
    /// An explanatory alert is on screen.
    case failed(VoiceFailure)

    /// The microphone is (about to be) open or its results are being collected.
    public var isCapturing: Bool {
        switch self {
        case .starting, .listening, .finishing: true
        default: false
        }
    }

    public var isIdle: Bool { self == .idle }
}

public enum VoiceFinishReason: Hashable, Sendable {
    /// Done (or the mic key again): the transcript goes to review or is sent.
    case done
    /// The language was switched while listening: the recogniser restarts in the new
    /// language and the transcript continues.
    case languageSwitch
}

/// Why a dictation could not run. Never contains transcript text.
public enum VoiceFailure: Hashable, Sendable {
    case microphoneDenied
    /// Not used by the SpeechAnalyzer path (it needs the microphone only); kept for a
    /// recogniser that asks for the speech-recognition permission.
    case speechRecognitionDenied
    /// The on-device recogniser has no model for the language.
    case unsupportedLanguage(VoiceLanguage)
    /// The device cannot run the on-device recogniser at all.
    case unavailableOnDevice
    case downloadFailed(detail: String)
    case captureFailed(detail: String)

    public var title: String {
        switch self {
        case .microphoneDenied: "Microphone access is off"
        case .speechRecognitionDenied: "Speech recognition is off"
        case .unsupportedLanguage(let language): "\(language.englishName) is not available on this device"
        case .unavailableOnDevice: "Voice input is not available"
        case .downloadFailed: "The speech model was not installed"
        case .captureFailed: "Voice input stopped"
        }
    }

    public var message: String {
        switch self {
        case .microphoneDenied:
            "Moshammer needs the microphone to dictate. Allow it in Settings › Moshammer › Microphone."
        case .speechRecognitionDenied:
            "Moshammer needs speech recognition to dictate. Allow it in Settings › Moshammer › Speech Recognition."
        case .unsupportedLanguage(let language):
            "iOS has no on-device speech model for \(language.englishName) on this iPhone. Moshammer never sends audio to a server, so this language cannot be dictated here."
        case .unavailableOnDevice:
            "This iPhone does not support on-device speech recognition. Moshammer never sends audio to a server."
        case .downloadFailed(let detail):
            "iOS could not download the speech model. Check the network connection and free storage, then try again.\n\n\(detail)"
        case .captureFailed(let detail):
            "The microphone or the recogniser could not be used.\n\n\(detail)"
        }
    }

    /// The alert offers "Open Settings" (a permission the user can change there).
    public var offersSettings: Bool {
        switch self {
        case .microphoneDenied, .speechRecognitionDenied: true
        default: false
        }
    }
}

public enum VoicePermission: Hashable, Sendable {
    case granted
    case microphoneDenied
    case speechRecognitionDenied
}

/// The system's answer about a language's on-device model.
public enum VoiceAssetStatus: Hashable, Sendable {
    case installed
    /// Supported, but the model must be downloaded first (or is being downloaded).
    case needsDownload
    case unsupportedLanguage
    case unavailableOnDevice
    case failed(detail: String)
}

/// Something outside the dictation that ends listening.
public enum VoiceInterruption: Hashable, Sendable {
    /// Phone call, Siri, another app taking the microphone.
    case audioSession
    /// Headphones or AirPods connected or disconnected.
    case routeChange
    case appBackgrounded
    /// The app lock covers the screen.
    case appLocked
    /// Another session came on screen.
    case sessionSwitched
    /// The session the dictation was for is gone (or the terminal screen is).
    case sessionClosed
    /// Push-to-talk: the touch that held the mic key was taken away (an alert, the app
    /// switcher) instead of being lifted.
    case touchLost

    /// The dictation belonged to a session that is no longer on screen: everything is
    /// dropped. The others keep the partial transcript for review.
    public var discardsTranscript: Bool {
        switch self {
        case .sessionSwitched, .sessionClosed: true
        default: false
        }
    }
}

public enum VoiceCue: Hashable, Sendable {
    case started
    case stopped
}

/// A short remark for the terminal's toast.
public enum VoiceNotice: Hashable, Sendable {
    case languageChanged(VoiceLanguage)
    case nothingRecognized
    case interrupted(VoiceInterruption)
    /// The recogniser stopped by itself; what it had is in the review field.
    case stoppedEarly
    case modelInstalled(VoiceLanguage)
    /// The mic key was pressed while the review field is open.
    case reviewOpen

    public var text: String {
        switch self {
        case .languageChanged(let language): "Voice language: \(language.displayName)"
        case .nothingRecognized: "Nothing was recognised."
        case .interrupted(.audioSession): "Voice input was interrupted."
        case .interrupted(.routeChange): "The audio device changed; voice input stopped."
        case .interrupted: "Voice input stopped."
        case .stoppedEarly: "Voice input stopped early. Check the text before sending."
        case .modelInstalled(let language): "\(language.englishName) speech model installed. Use the mic key to dictate."
        case .reviewOpen: "Send or cancel the dictated text first."
        }
    }
}

public enum VoiceEvent: Hashable, Sendable {
    /// The key bar's voice action. `language` and `mode` are the profile's current
    /// settings; they are used when a dictation starts.
    case micPressed(language: VoiceLanguage, mode: VoiceMode)
    /// Push-to-talk: the mic key is being held (`VoiceHoldGesture.Output.began`).
    /// `permissionKnown` is false when the microphone permission has never been answered:
    /// the hold then only brings up the system's question and records nothing.
    case holdBegan(language: VoiceLanguage, mode: VoiceMode, permissionKnown: Bool)
    /// The held mic key was let go: the dictation ends and is sent (or reviewed).
    case holdEnded
    /// The touch on the held mic key was taken away by the system.
    case holdLost
    /// The DE/EN action (key bar or overlay). `profileLanguage` is the profile's current
    /// language, used while no dictation runs.
    case languageToggle(profileLanguage: VoiceLanguage)
    case donePressed
    case cancelPressed
    case permission(VoicePermission)
    /// The asset check for `language` finished.
    case assets(VoiceAssetStatus, language: VoiceLanguage)
    case downloadConfirmed
    case downloadDeclined
    case downloadProgress(Double)
    case downloadFinished
    case downloadFailed(detail: String)
    case captureStarted
    case captureFailed(detail: String)
    /// A result from the recogniser.
    case recognized(String, isFinal: Bool)
    /// The recogniser's result stream ended (after `finishCapture`, or by itself).
    case captureEnded
    case interrupted(VoiceInterruption)
    case reviewSend(String, enter: Bool)
    case reviewCancel
    case failureDismissed
}

/// What the app must do, in order.
public enum VoiceEffect: Hashable, Sendable {
    /// Ask for the microphone; answer with `.permission`.
    case requestPermission
    /// Check the language's model; answer with `.assets(_, language:)`. Replaces a check
    /// that is still running.
    case prepare(VoiceLanguage)
    /// Ask the user whether to download the model; answer with `.downloadConfirmed` or
    /// `.downloadDeclined`.
    case promptDownload(VoiceLanguage)
    /// Download the model; report `.downloadProgress`, then `.downloadFinished` or
    /// `.downloadFailed`.
    case startDownload(VoiceLanguage)
    /// Start the recogniser and the microphone; answer with `.captureStarted` or
    /// `.captureFailed`, then `.recognized` results.
    case startCapture(VoiceLanguage)
    /// Stop the microphone and let the recogniser finalise; answer with `.captureEnded`
    /// (the app enforces a time-out).
    case finishCapture
    /// Stop whatever is in flight at once (check, download, capture, prompts) and release
    /// the audio session. No answer is expected; late answers are ignored.
    case abort
    case send(VoiceSendPlan)
    case presentFailure(VoiceFailure)
    case notice(VoiceNotice)
    /// Haptic cue.
    case cue(VoiceCue)
    /// Save the language as the profile's `voice.language`.
    case persistLanguage(VoiceLanguage)
}

/// The rules of voice input (PLAN M8), without audio, speech or UI. The app's
/// `VoiceInputController` feeds it events and performs the effects; the overlay is drawn
/// from `phase`, `transcript` and `language`.
///
/// ```
/// idle ─mic→ requestingPermission ─granted→ checkingAssets ─installed→ starting ─→ listening
///                  │denied                    │needsDownload              │failed
///                  ▼                          ▼                           ▼
///               failed            confirmingDownload ─yes→ downloading   failed
///                                                             │finished → idle (+ notice)
/// listening ─Done/mic→ finishing(.done) ─ended→ review(text) | send → idle
/// listening ─DE/EN→ finishing(.languageSwitch) ─ended→ checkingAssets (transcript kept)
/// ```
/// - **Cancel** drops the transcript and returns to `idle` from every phase.
/// - **Interruptions** (audio session, route change, background, app lock) stop listening
///   at once. Whatever was heard, tentative words included, goes to the review field,
///   whatever the profile's mode: nothing is sent after an interruption without the user
///   looking at it. With nothing heard the machine returns to `idle`.
/// - **Session switch / close** drops everything, the review field included.
/// - **A model download** is not interrupted by the background or the lock (it is the
///   system's download); when it finishes, the user starts dictating with the mic key.
/// - **Push-to-talk** (`holdBegan` … `holdEnded`) runs through the same phases; the key
///   being held replaces the two taps:
///   - `holdEnded` while listening is Done: the transcript is sent as the mode says.
///   - Let go before the microphone is open (the permission and model checks, or the
///     recogniser starting): nothing is recorded, nothing is sent, nothing is shown.
///   - First use: when the permission has to be asked, or the model has to be downloaded,
///     the hold runs that flow and never opens the microphone afterwards; the user holds
///     the key again when it is done.
///   - Sliding away cancels (`cancelPressed`). A touch taken away by the system
///     (`holdLost`) while listening is an interruption: the text goes to the review field.
/// - There is one machine for the whole app: one capture at a time.
/// - End-of-utterance silence does not end a dictation: only Done (or the mic key) does.
public struct VoiceMachine: Sendable {
    public private(set) var phase = VoicePhase.idle
    public private(set) var transcript = VoiceTranscript()
    /// The language of the running dictation.
    public private(set) var language = VoiceLanguage.en
    public private(set) var mode = VoiceMode.autoSend

    /// Push-to-talk: the state of the hold that started the running dictation.
    private enum Hold: Hashable, Sendable {
        /// The key is down: the microphone opens as soon as it can.
        case held
        /// The key was let go (or must be taken as let go) before the microphone opened:
        /// the checks finish, the microphone stays closed.
        case released
    }

    private var hold: Hold?

    /// The running dictation was started by holding the mic key, which is still down.
    public var isHeld: Bool { hold == .held }

    public init() {}

    public mutating func handle(_ event: VoiceEvent) -> [VoiceEffect] {
        let effects = step(event)
        // A hold belongs to the dictation it started.
        switch phase {
        case .requestingPermission, .checkingAssets, .starting, .listening, .finishing: break
        case .idle, .confirmingDownload, .downloading, .review, .failed: hold = nil
        }
        return effects
    }

    private mutating func step(_ event: VoiceEvent) -> [VoiceEffect] {
        // Events that mean the same in every phase.
        switch event {
        case .cancelPressed:
            return phase.isIdle ? [] : cancel()
        case .interrupted(let interruption):
            return interrupt(interruption)
        case .holdEnded:
            return holdEnded()
        case .holdLost:
            return holdLost()
        case .holdBegan(let language, let mode, let permissionKnown):
            switch phase {
            case .idle:
                self.language = language
                self.mode = mode
                transcript.reset()
                hold = permissionKnown ? .held : .released
                phase = .requestingPermission
                return [.requestPermission]
            case .review:
                return [.notice(.reviewOpen)]
            default:
                // Something is running already (a dictation started by a tap, a download):
                // this hold is not part of it, and its end must not end it.
                return []
            }
        default:
            break
        }

        switch phase {
        case .idle:
            switch event {
            case .micPressed(let language, let mode):
                self.language = language
                self.mode = mode
                transcript.reset()
                hold = nil
                phase = .requestingPermission
                return [.requestPermission]
            case .languageToggle(let profileLanguage):
                let new = profileLanguage.toggled
                return [.persistLanguage(new), .notice(.languageChanged(new))]
            default:
                return []
            }

        case .requestingPermission:
            switch event {
            case .permission(.granted):
                phase = .checkingAssets
                return [.prepare(language)]
            case .permission(.microphoneDenied):
                return fail(.microphoneDenied)
            case .permission(.speechRecognitionDenied):
                return fail(.speechRecognitionDenied)
            case .languageToggle:
                language = language.toggled
                return [.persistLanguage(language)]
            default:
                return []
            }

        case .checkingAssets:
            switch event {
            case .assets(let status, let checked) where checked == language:
                switch status {
                case .installed:
                    if hold == .released {
                        // Push-to-talk, and the key is up again: the microphone stays closed.
                        // What was said before a language switch is not lost.
                        return transcript.isEmpty ? settle(aborting: false) : conclude()
                    }
                    phase = .starting
                    return [.startCapture(language)]
                case .needsDownload:
                    phase = .confirmingDownload
                    return [.promptDownload(language)]
                case .unsupportedLanguage:
                    return failKeepingText(.unsupportedLanguage(language))
                case .unavailableOnDevice:
                    return failKeepingText(.unavailableOnDevice)
                case .failed(let detail):
                    return failKeepingText(.captureFailed(detail: detail))
                }
            case .languageToggle:
                language = language.toggled
                return [.persistLanguage(language), .prepare(language)]
            default:
                return []
            }

        case .confirmingDownload:
            switch event {
            case .downloadConfirmed:
                phase = .downloading(fraction: 0)
                return [.startDownload(language)]
            case .downloadDeclined:
                return settle(aborting: true)
            default:
                return []
            }

        case .downloading:
            switch event {
            case .downloadProgress(let fraction):
                phase = .downloading(fraction: min(max(fraction, 0), 1))
                return []
            case .downloadFinished:
                // After a download of unknown length the user is not mid-sentence: no
                // microphone opens by itself.
                let installed = language
                return settle(aborting: false) + [.notice(.modelInstalled(installed))]
            case .downloadFailed(let detail):
                return failKeepingText(.downloadFailed(detail: detail))
            case .languageToggle:
                language = language.toggled
                phase = .checkingAssets
                return [.abort, .persistLanguage(language), .prepare(language)]
            default:
                return []
            }

        case .starting:
            switch event {
            case .captureStarted:
                phase = .listening
                return [.cue(.started)]
            case .captureFailed(let detail):
                return [.abort] + failKeepingText(.captureFailed(detail: detail))
            case .languageToggle:
                language = language.toggled
                phase = .checkingAssets
                return [.abort, .persistLanguage(language), .prepare(language)]
            default:
                return []
            }

        case .listening:
            switch event {
            case .recognized(let text, let isFinal):
                transcript.apply(text, isFinal: isFinal)
                return []
            case .donePressed, .micPressed:
                phase = .finishing(.done)
                return [.finishCapture, .cue(.stopped)]
            case .languageToggle:
                language = language.toggled
                phase = .finishing(.languageSwitch)
                return [.persistLanguage(language), .finishCapture]
            case .captureEnded:
                return stopEarly()
            case .captureFailed(let detail):
                return stopEarly(failure: .captureFailed(detail: detail))
            default:
                return []
            }

        case .finishing(let reason):
            switch event {
            case .recognized(let text, let isFinal):
                transcript.apply(text, isFinal: isFinal)
                return []
            case .captureEnded:
                transcript.sealVolatile()
                switch reason {
                case .done: return conclude()
                case .languageSwitch:
                    phase = .checkingAssets
                    return [.prepare(language)]
                }
            case .captureFailed:
                // The last words may be missing: the user looks at the text first.
                transcript.sealVolatile()
                switch reason {
                case .done:
                    return [.abort] + (transcript.isEmpty ? settle(aborting: false) + [.notice(.nothingRecognized)]
                        : settle(aborting: false) + [.notice(.stoppedEarly)])
                case .languageSwitch:
                    phase = .checkingAssets
                    return [.abort, .prepare(language)]
                }
            case .donePressed, .micPressed:
                if reason == .languageSwitch {
                    phase = .finishing(.done)
                    return [.cue(.stopped)]
                }
                return []
            case .languageToggle:
                guard reason == .languageSwitch else { return [] }
                language = language.toggled
                return [.persistLanguage(language)]
            default:
                return []
            }

        case .review:
            switch event {
            case .reviewSend(let text, let enter):
                phase = .idle
                transcript.reset()
                return VoiceSendPlan.reviewed(text, enter: enter).map { [.send($0)] } ?? []
            case .reviewCancel:
                phase = .idle
                transcript.reset()
                return []
            case .languageToggle:
                language = language.toggled
                return [.persistLanguage(language), .notice(.languageChanged(language))]
            case .micPressed:
                return [.notice(.reviewOpen)]
            default:
                return []
            }

        case .failed:
            switch event {
            case .failureDismissed:
                return settle(aborting: false)
            default:
                return []
            }
        }
    }

    // MARK: Push-to-talk

    /// The held mic key was let go.
    private mutating func holdEnded() -> [VoiceEffect] {
        guard hold == .held else { return [] }
        switch phase {
        case .requestingPermission, .checkingAssets:
            // The answers are still on their way; they must not open the microphone.
            hold = .released
            return []
        case .starting:
            // The microphone was about to open. Nothing was heard in this hold.
            hold = nil
            return [.abort] + (transcript.isEmpty ? settle(aborting: false) : conclude())
        case .listening:
            phase = .finishing(.done)
            return [.finishCapture, .cue(.stopped)]
        case .finishing(.languageSwitch):
            phase = .finishing(.done)
            return [.cue(.stopped)]
        default:
            return []
        }
    }

    /// The touch on the held mic key was taken away.
    private mutating func holdLost() -> [VoiceEffect] {
        guard hold == .held else { return [] }
        switch phase {
        case .requestingPermission, .checkingAssets:
            // Typically the permission question itself took the touch: the flow goes on.
            hold = .released
            return []
        default:
            return interrupt(.touchLost)
        }
    }

    // MARK: Endings

    /// Cancel: everything is dropped.
    private mutating func cancel() -> [VoiceEffect] {
        let wasListening = phase == .listening
        let needsAbort: Bool
        switch phase {
        case .review: needsAbort = false
        default: needsAbort = true
        }
        phase = .idle
        transcript.reset()
        var effects: [VoiceEffect] = needsAbort ? [.abort] : []
        if wasListening { effects.append(.cue(.stopped)) }
        return effects
    }

    private mutating func interrupt(_ interruption: VoiceInterruption) -> [VoiceEffect] {
        if interruption.discardsTranscript {
            return phase.isIdle ? [] : cancel()
        }
        switch phase {
        case .idle, .review:
            return []
        case .downloading:
            // The system's download goes on; nothing listens.
            return []
        case .listening:
            transcript.sealVolatile()
            return [.abort, .cue(.stopped)] + settle(aborting: false) + [.notice(.interrupted(interruption))]
        case .finishing:
            transcript.sealVolatile()
            return [.abort] + settle(aborting: false) + [.notice(.interrupted(interruption))]
        case .requestingPermission, .checkingAssets, .confirmingDownload, .starting, .failed:
            // Nothing new was heard; a transcript from before a language switch is kept.
            return settle(aborting: true)
        }
    }

    /// The recogniser ended while listening, without being asked to.
    private mutating func stopEarly(failure: VoiceFailure? = nil) -> [VoiceEffect] {
        transcript.sealVolatile()
        if transcript.isEmpty, let failure {
            return [.abort, .cue(.stopped)] + fail(failure)
        }
        let notice: VoiceNotice = transcript.isEmpty ? .nothingRecognized : .stoppedEarly
        return [.abort, .cue(.stopped)] + settle(aborting: false) + [.notice(notice)]
    }

    /// Done, and the recogniser has delivered its last results: review or send.
    private mutating func conclude() -> [VoiceEffect] {
        let text = transcript.text
        guard !text.isEmpty else {
            phase = .idle
            transcript.reset()
            return [.notice(.nothingRecognized)]
        }
        if let plan = VoiceSendPlan.automatic(transcript: text, mode: mode) {
            phase = .idle
            transcript.reset()
            return [.send(plan)]
        }
        phase = .review(text)
        return []
    }

    /// Leaves an unfinished dictation without sending: the review field when there is
    /// text, otherwise `idle`.
    private mutating func settle(aborting: Bool) -> [VoiceEffect] {
        transcript.sealVolatile()
        let text = transcript.text
        if text.isEmpty {
            phase = .idle
            transcript.reset()
        } else {
            phase = .review(text)
        }
        return aborting ? [.abort] : []
    }

    private mutating func fail(_ failure: VoiceFailure) -> [VoiceEffect] {
        phase = .failed(failure)
        return [.presentFailure(failure)]
    }

    /// A failure after a language switch mid-dictation must not lose what was said
    /// before: the alert is shown, and dismissing it opens the review field.
    private mutating func failKeepingText(_ failure: VoiceFailure) -> [VoiceEffect] {
        transcript.sealVolatile()
        return fail(failure)
    }
}
