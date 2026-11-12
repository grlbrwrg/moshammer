#if canImport(UIKit) && canImport(Speech)
import Combine
import MoshammerConfig
import SessionKit
import TerminalCore
import UIKit

/// Voice input on the terminal screen (PLAN M8, ADR 0012): where the panel sits, where
/// its settings come from, and how its text reaches the session.
extension TerminalViewController {
    /// Called once from `viewDidLoad`.
    func installVoice() {
        // The panel floats over the terminal's last rows, right above the key bar.
        let overlay = voice.overlay
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(overlay, aboveSubview: terminalView)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 6),
            overlay.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            overlay.bottomAnchor.constraint(equalTo: keyBar.topAnchor, constant: -6),
            overlay.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
        ])

        terminalView.onVoiceEffect = { [weak self] effect in
            switch effect {
            case .startVoice: self?.voice.micPressed()
            case .toggleVoiceLanguage: self?.voice.toggleLanguage()
            default: break
            }
        }

        // Push-to-talk: the mic key reports its touch instead of the `voice` action.
        keyBar.onMicHold = { [weak self] output in self?.voice.hold(output) }

        voice.host = VoiceInputController.Host(
            settings: { [weak self] in self?.voiceSettings ?? VoiceSettings() },
            canSend: { [weak self] in self?.terminalView.canSendVoice ?? false },
            send: { [weak self] plan in self?.terminalView.sendVoice(plan) },
            toast: { [weak self] text in self?.terminalView.showToast(text) },
            persistLanguage: { [weak self] language in self?.persistVoiceLanguage(language) },
            promptDownload: { [weak self] language, answer in self?.presentVoiceDownloadPrompt(language, answer: answer) },
            presentFailure: { [weak self] failure, dismissed in
                self?.presentVoiceFailure(failure, dismissed: dismissed)
            },
            dismissPrompts: { [weak self] in self?.dismissVoiceAlert() },
            terminalHasKeyboard: { [weak self] in self?.terminalView.isFirstResponder ?? false },
            focusTerminal: { [weak self] in _ = self?.terminalView.becomeFirstResponder() },
            stateChanged: { [weak self] in self?.refreshVoiceKeys() })

        let app = manager.app
        // The app lock: nothing listens behind it. `sink` runs before the property
        // changes, so the new value is the one passed in.
        voice.retain(
            app.lock.$isLocked.sink { [weak self] locked in
                if locked { self?.voice.interrupt(.appLocked) }
            })
        voice.retain(
            app.lock.$isCovered.sink { [weak self] covered in
                if covered { self?.voice.appCovered() }
            })
        // The profile editor or a hand edit changed the language: relabel the DE/EN key.
        voice.retain(
            app.$configuration.sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in self?.refreshVoiceKeys() }
            })
    }

    /// The voice settings of the session on screen: the profile's entry in the current
    /// config (so the profile editor and the DE/EN key act on live sessions too), with a
    /// language toggle that could not be saved on top.
    var voiceSettings: VoiceSettings {
        let id = session.profileID
        var settings = manager.app.configuration.profile(id: id)?.voice ?? session.resolved.profile.voice
        if let unsaved = voice.unsavedLanguages[id] { settings.language = unsaved }
        return settings
    }

    /// The DE/EN key shows the language; the mic key is highlighted while a dictation runs.
    func refreshVoiceKeys() {
        let language = voice.activeLanguage ?? voiceSettings.language
        keyBar.setVoice(languageLabel: language.shortLabel, active: voice.isActive)
        keyBar.pushToTalk = voiceSettings.activation == .pushToTalk
    }

    /// "Remembered per profile": writes `voice.language` to config.toml through the app's
    /// normal save path (backup file, "comments will be lost" question). Until the file
    /// has it, the choice is kept in memory.
    private func persistVoiceLanguage(_ language: VoiceLanguage) {
        let id = session.profileID
        let app = manager.app
        guard let new = VoiceLanguageSetting.setting(language, forProfile: id, in: app.configuration) else {
            if app.configuration.profile(id: id)?.voice.language == language {
                voice.unsavedLanguages[id] = nil
            } else {
                // The profile is no longer in the file: this run only.
                voice.unsavedLanguages[id] = language
            }
            refreshVoiceKeys()
            return
        }
        voice.unsavedLanguages[id] = language
        refreshVoiceKeys()
        app.apply(new) { [weak self] saved in
            guard let self else { return }
            if saved {
                self.voice.unsavedLanguages[id] = nil
            } else {
                self.terminalView.showToast(
                    "Voice language is \(language.displayName) until the app ends; the setting was not saved.")
            }
            self.refreshVoiceKeys()
        }
    }

    // MARK: Alerts

    private func presentVoiceAlert(_ alert: UIAlertController) {
        alert.view.tag = Self.voiceAlertTag
        // Above whatever is up already (the session picker sheet, for example).
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        presenter.present(alert, animated: true)
    }

    /// Takes down a voice alert that is still on screen (the dictation was interrupted).
    private func dismissVoiceAlert() {
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController {
            if next is UIAlertController, next.view.tag == Self.voiceAlertTag, !next.isBeingDismissed {
                next.dismiss(animated: false)
                return
            }
            presenter = next
        }
    }

    private static var voiceAlertTag: Int { 0x766F6963 }

    /// The model download is the one network use of voice input, and it is the system's:
    /// it starts only after this question.
    private func presentVoiceDownloadPrompt(_ language: VoiceLanguage, answer: @escaping (Bool) -> Void) {
        let alert = UIAlertController(
            title: "Download the \(language.englishName) speech model?",
            message:
                "Dictation runs on this iPhone. iOS downloads the \(language.englishName) model from Apple once and shares it with other apps. iOS does not report its size in advance; Wi-Fi is recommended.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Not now", style: .cancel) { _ in answer(false) })
        alert.addAction(UIAlertAction(title: "Download", style: .default) { _ in answer(true) })
        presentVoiceAlert(alert)
    }

    private func presentVoiceFailure(_ failure: VoiceFailure, dismissed: @escaping () -> Void) {
        let alert = UIAlertController(title: failure.title, message: failure.message, preferredStyle: .alert)
        if failure.offersSettings {
            alert.addAction(
                UIAlertAction(title: "Open Settings", style: .default) { _ in
                    dismissed()
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                })
        }
        alert.addAction(UIAlertAction(title: failure.offersSettings ? "Not now" : "OK", style: .cancel) { _ in dismissed() })
        presentVoiceAlert(alert)
    }
}

extension TerminalView {
    /// There is a connection to send to.
    var canSendVoice: Bool { input != nil && pump?.connectionState.isConnected == true }

    /// Sends dictated text through the session's single `InputController`
    /// (`SessionKit.VoiceSend`: bracketed paste when the remote program enabled it,
    /// otherwise on one line; sticky modifiers untouched).
    func sendVoice(_ plan: VoiceSendPlan) {
        withInput { VoiceSend.effects(for: plan, with: $0) }
    }
}
#endif
