#if canImport(UIKit) && canImport(Speech)
import Combine
import MoshammerConfig
import SessionKit
import UIKit

/// Voice input for the terminal screen (PLAN M8, ADR 0012): owns the recogniser and the
/// microphone (`VoiceRecognizer`), runs the rules (`SessionKit.VoiceMachine`) and draws
/// the panel (`VoiceOverlayView`).
///
/// There is one controller for the one terminal screen, so there is one capture at a time
/// across all sessions. The terminal's view controller tells it when the session on
/// screen changes or goes away; that cancels the dictation.
///
/// What it needs from the terminal comes through `Host`: the profile's voice settings,
/// the way to send text (the session's single `InputController`), toasts and alerts.
@MainActor
final class VoiceInputController {
    struct Host {
        /// The voice settings of the session on screen.
        var settings: () -> VoiceSettings
        /// The session on screen can take input right now.
        var canSend: () -> Bool
        /// Sends through the session's input controller.
        var send: (VoiceSendPlan) -> Void
        var toast: (String) -> Void
        /// Saves the language as the profile's `voice.language`.
        var persistLanguage: (VoiceLanguage) -> Void
        /// "Download the German speech model?"; answers once.
        var promptDownload: (VoiceLanguage, _ answer: @escaping (Bool) -> Void) -> Void
        /// The explanatory alert; `dismissed` when the user closed it.
        var presentFailure: (VoiceFailure, _ dismissed: @escaping () -> Void) -> Void
        /// Takes down a prompt or alert of ours that is still up.
        var dismissPrompts: () -> Void
        /// The terminal holds the keyboard.
        var terminalHasKeyboard: () -> Bool
        /// Gives the keyboard back to the terminal.
        var focusTerminal: () -> Void
        /// The mic key's highlight or the DE/EN label may have changed.
        var stateChanged: () -> Void
    }

    let overlay = VoiceOverlayView()
    var host: Host?

    /// A language chosen with the DE/EN key that is not in the config file (yet): the save
    /// is waiting for the "comments will be lost" answer, or it failed. Per profile id.
    var unsavedLanguages: [String: VoiceLanguage] = [:]

    private var machine = VoiceMachine()
    private let recognizer = VoiceRecognizer()
    private var pending: [VoiceEvent] = []
    private var isHandling = false
    private var levelTimer: Timer?
    /// The terminal had the keyboard when the review field took it.
    private var returnKeyboardToTerminal = false
    /// Push-to-talk: the finger holding the mic key is far enough away to cancel.
    private var cancelArmed = false
    private var retained: [AnyCancellable] = []
    private var observers: [any NSObjectProtocol] = []

    private let startHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let stopHaptic = UIImpactFeedbackGenerator(style: .light)

    init() {
        recognizer.onEvent = { [weak self] event in self?.handle(event) }
        overlay.onCancel = { [weak self] in self?.handle(.cancelPressed) }
        overlay.onDone = { [weak self] in self?.handle(.donePressed) }
        overlay.onToggleLanguage = { [weak self] in self?.toggleLanguage() }
        overlay.onSend = { [weak self] text, enter in self?.sendReviewed(text, enter: enter) }

        observers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handle(.interrupted(.appBackgrounded)) }
            })
    }

    // MARK: For the terminal screen

    /// The microphone is open or about to be (the mic key's highlight).
    var isActive: Bool {
        switch machine.phase {
        case .idle, .review, .failed: false
        default: true
        }
    }

    /// The language of the running dictation, if any.
    var activeLanguage: VoiceLanguage? { machine.phase.isIdle ? nil : machine.language }

    /// The key bar's (or a gesture's) voice action: starts a dictation, or ends the
    /// running one like Done.
    func micPressed() {
        guard let host else { return }
        let settings = host.settings()
        // Without a connection nothing can be sent when the dictation ends: the text then
        // waits in the review field, whatever the profile's mode.
        let mode = host.canSend() ? settings.mode : .review
        handle(.micPressed(language: settings.language, mode: mode))
    }

    /// The mic key's touch in push-to-talk mode (`SessionKit.VoiceHoldGesture`, fed by the
    /// key bar). The rules are the machine's; this only passes them on.
    func hold(_ output: VoiceHoldGesture.Output) {
        guard let host else { return }
        switch output {
        case .touched:
            // Load the model while the hold delay runs. Nothing is shown or heard yet.
            if machine.phase.isIdle { recognizer.prewarm(host.settings().language) }
        case .abandoned:
            if machine.phase.isIdle { recognizer.discardPrewarm() }
        case .tapped:
            if machine.phase.isIdle {
                recognizer.discardPrewarm()
                host.toast("Hold to talk")
            } else {
                // Something is running or waiting (a dictation started another way, the
                // review field): the key does what a tap does in toggle mode.
                micPressed()
            }
        case .began:
            let settings = host.settings()
            let mode = host.canSend() ? settings.mode : .review
            cancelArmed = false
            handle(.holdBegan(language: settings.language, mode: mode, permissionKnown: recognizer.permissionKnown))
        case .cancelArmed(let armed):
            cancelArmed = armed
            render()
        case .released:
            cancelArmed = false
            handle(.holdEnded)
        case .cancelled:
            cancelArmed = false
            if machine.isHeld { handle(.cancelPressed) }
        case .lost:
            cancelArmed = false
            handle(.holdLost)
        }
    }

    /// The DE/EN action.
    func toggleLanguage() {
        guard let settings = host?.settings() else { return }
        handle(.languageToggle(profileLanguage: settings.language))
    }

    func interrupt(_ interruption: VoiceInterruption) {
        handle(.interrupted(interruption))
    }

    /// The app's content was covered (app switcher, Control Centre, Siri, a system
    /// prompt): the microphone does not stay open behind the cover. Asking for the
    /// microphone permission covers the app too; that must not cancel the request.
    func appCovered() {
        if machine.phase.isCapturing { handle(.interrupted(.appLocked)) }
    }

    /// Keeps a subscription alive for as long as the controller lives.
    func retain(_ subscription: AnyCancellable) {
        retained.append(subscription)
    }

    /// The terminal screen is going away.
    func tearDown() {
        handle(.interrupted(.sessionClosed))
        retained = []
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        host = nil
    }

    // MARK: Machine

    /// Events may arrive while one is being handled (a permission that is already
    /// granted answers at once): they are queued, so effects run in order.
    private func handle(_ event: VoiceEvent) {
        pending.append(event)
        guard !isHandling else { return }
        isHandling = true
        defer { isHandling = false }
        while !pending.isEmpty {
            let next = pending.removeFirst()
            let before = machine.phase
            let effects = machine.handle(next)
            for effect in effects { perform(effect) }
            phaseChanged(from: before)
        }
        render()
        host?.stateChanged()
    }

    private func perform(_ effect: VoiceEffect) {
        switch effect {
        case .requestPermission:
            recognizer.requestPermission()
        case .prepare(let language):
            recognizer.prepare(language)
        case .promptDownload(let language):
            host?.promptDownload(language) { [weak self] yes in
                self?.handle(yes ? .downloadConfirmed : .downloadDeclined)
            }
        case .startDownload(let language):
            recognizer.startDownload(language)
        case .startCapture(let language):
            recognizer.startCapture(language)
        case .finishCapture:
            recognizer.finishCapture()
        case .abort:
            recognizer.abort()
            host?.dismissPrompts()
        case .send(let plan):
            if host?.canSend() == true {
                host?.send(plan)
            } else {
                host?.toast("The session is not connected; the dictated text was not sent.")
            }
        case .presentFailure(let failure):
            host?.presentFailure(failure) { [weak self] in self?.handle(.failureDismissed) }
        case .notice(let notice):
            host?.toast(notice.text)
        case .cue(.started):
            startHaptic.impactOccurred()
        case .cue(.stopped):
            stopHaptic.impactOccurred()
        case .persistLanguage(let language):
            host?.persistLanguage(language)
        }
    }

    private func phaseChanged(from old: VoicePhase) {
        let new = machine.phase
        guard new != old else { return }
        if new == .listening {
            startLevelTimer()
        } else if old == .listening {
            stopLevelTimer()
        }
        if new == .starting { startHaptic.prepare() }
        // A recogniser loaded for a hold that never recorded is not kept around.
        if new.isIdle { recognizer.discardPrewarm() }

        let wasReview: Bool
        if case .review = old { wasReview = true } else { wasReview = false }
        if case .review(let text) = new {
            if !wasReview {
                returnKeyboardToTerminal = host?.terminalHasKeyboard() ?? false
                overlay.beginReview(text: text)
            }
        } else if wasReview {
            // Hide the field first, then hand the keyboard back, so it does not drop in
            // between.
            let hadKeyboard = overlay.isEditing
            if returnKeyboardToTerminal, hadKeyboard { host?.focusTerminal() }
            returnKeyboardToTerminal = false
        }
    }

    private func render() {
        switch machine.phase {
        case .idle, .confirmingDownload, .failed:
            overlay.show(.hidden)
        case .requestingPermission, .checkingAssets, .starting:
            overlay.show(.status("Preparing voice input…", progress: nil))
        case .downloading(let fraction):
            let percent = Int((fraction * 100).rounded())
            overlay.show(
                .status("Downloading \(machine.language.englishName) speech model… \(percent) %", progress: fraction))
        case .listening:
            let hold: VoiceOverlayView.Hold = machine.isHeld ? (cancelArmed ? .cancelArmed : .held) : .none
            overlay.show(
                .listening(
                    finalized: machine.transcript.displayFinalized, volatile: machine.transcript.displayVolatile,
                    language: machine.language, finishing: false, hold: hold))
        case .finishing:
            overlay.show(
                .listening(
                    finalized: machine.transcript.displayFinalized, volatile: machine.transcript.displayVolatile,
                    language: machine.language, finishing: true, hold: .none))
        case .review:
            overlay.show(.review)
        }
    }

    private func sendReviewed(_ text: String, enter: Bool) {
        // Not connected: keep the text where it is instead of losing it.
        guard host?.canSend() == true else {
            host?.toast("The session is not connected. The text stays here.")
            return
        }
        handle(.reviewSend(text, enter: enter))
    }

    // MARK: Level meter

    private func startLevelTimer() {
        stopLevelTimer()
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.overlay.setLevel(self.recognizer.level)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }
}
#endif
