#if canImport(UIKit)
import Combine
import Foundation
import KeyStore
import MoshammerConfig
import SessionKit
import Transport
import UIKit

/// The optional sync of config.toml with a file on one of the user's hosts (ADR 0017), so
/// that a coding agent there can edit it. Off by default.
///
/// The decisions are `SessionKit.ConfigSync` (pure, tested); this class is the plumbing:
/// when a check runs, the SSH connection with the profile's sign-in, and handing a host
/// version to `AppModel.apply` **after the user tapped Apply**. Nothing here shows a
/// prompt: a missing password or an unconfirmed host key is a status line. Only
/// config.toml is ever transferred. File content is never logged.
@MainActor
final class ConfigSyncController: ObservableObject {
    /// Stored in Application Support, not in config.toml: a pulled config cannot change it.
    @Published private(set) var settings: ConfigSyncSettings
    @Published private(set) var isBusy = false
    /// The result of the last check or push; `nil` before the first one.
    @Published private(set) var outcome: ConfigSyncOutcome?
    @Published private(set) var lastCheck: Date?

    private unowned let app: AppModel
    private let store: ConfigSyncSettingsStore
    private var debounce: Task<Void, Never>?
    private var checkWhenUncovered = false
    private var lockObserver: AnyCancellable?
    private var activeObserver: (any NSObjectProtocol)?

    /// The host's version saved for a merge ("Keep both").
    static let hostVersionFileName = "config.host.toml"

    init(app: AppModel, supportDirectory: URL) {
        self.app = app
        store = ConfigSyncSettingsStore(fileURL: supportDirectory.appending(path: "config-sync.json"))
        settings = store.load()

        // Launch and return to the foreground, once the lock cover is gone.
        lockObserver = app.lock.$isCovered.dropFirst().sink { [weak self] covered in
            guard !covered else { return }
            // `sink` runs before the property changes.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.foregroundCheck() } }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.foregroundCheck() }
        }
    }

    // MARK: Reading

    var target: ConfigSyncTarget {
        ConfigSyncTarget.resolve(settings: settings, configuration: app.configuration)
    }

    /// A change from the host (or a problem with its file) waits for the user.
    var needsAttention: Bool { settings.enabled && outcome?.needsAttention == true }

    /// One line for Settings and the sync screen.
    var statusLine: String {
        guard settings.enabled else { return "Off" }
        switch target {
        case .notConfigured: return "Choose a host"
        case .profileMissing: return "The sync host is no longer in the config"
        case .endpointChanged: return "The sync host's address changed: confirm it"
        case .ready: break
        }
        if isBusy { return "Checking…" }
        if app.configFileText() == nil { return "Paused: config.toml on this iPhone has errors" }
        guard let outcome else { return settings.pendingPush ? "Pending push" : "Not checked yet" }
        if case .unreachable(let failure) = outcome, settings.pendingPush {
            return "Pending push — \(failure.statusText)"
        }
        return outcome.checkResultText
    }

    // MARK: Settings

    private func update(_ new: ConfigSyncSettings) {
        guard new != settings else { return }
        settings = new
        try? store.save(new)
    }

    /// Turning the sync off leaves both files as they are.
    func setEnabled(_ enabled: Bool) {
        var new = settings
        new.enabled = enabled
        update(new)
        if enabled {
            check(manual: true)
        } else {
            debounce?.cancel()
            outcome = nil
        }
    }

    /// Chooses the host profile and the remote path. `nil` when it was accepted.
    func setTarget(profileID: String, remotePath: String) -> ConfigSyncPath.Problem? {
        guard let profile = app.configuration.profile(id: profileID) else { return .empty }
        switch ConfigSyncPath.validate(remotePath) {
        case .failure(let problem): return problem
        case .success(let path):
            var new = settings
            new.setTarget(profile: profile, remotePath: path)
            if new != settings { outcome = nil }
            update(new)
            return nil
        }
    }

    /// The sync host's address was changed (in the app, by hand, or by an applied host
    /// version): the user confirms that the sync goes there from now on.
    func confirmEndpoint() {
        guard case .endpointChanged(let profile, _, _) = target else { return }
        var new = settings
        new.setTarget(profile: profile, remotePath: settings.remotePath)
        outcome = nil
        update(new)
    }

    // MARK: When

    private func foregroundCheck() {
        guard !app.lock.isCovered else { return }
        let force = checkWhenUncovered
        checkWhenUncovered = false
        check(manual: false, force: force)
    }

    /// The phone's config changed (a save in the app, or a hand edit that was loaded): it
    /// goes to the host after a short wait, if the host's file did not change meanwhile.
    func localConfigChanged() {
        guard settings.enabled, settings.isConfigured, settings.lastSyncedHash != nil else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: ConfigSyncSchedule.pushDebounce)
            guard !Task.isCancelled, let self else { return }
            if self.app.lock.isCovered {
                self.checkWhenUncovered = true
            } else {
                self.check(manual: false, force: true)
            }
        }
    }

    /// "Check now" (`manual`), and the automatic checks. Fetches the host's file and
    /// validates it; never applies it. Does nothing while another step runs.
    func check(manual: Bool, force: Bool = false) {
        guard
            ConfigSyncSchedule.shouldCheck(
                settings: settings, lockCovered: app.lock.isCovered, busy: isBusy, manual: manual || force,
                lastCheck: lastCheck, now: Date())
        else { return }
        run { local, remote, settings in
            await ConfigSync.check(localText: local, settings: settings, remote: remote)
        }
    }

    /// "Push current config to the host": the first push, and overwriting the host's file
    /// with the phone's version when the user chose that.
    func pushNow() {
        guard settings.enabled, settings.isConfigured, !isBusy else { return }
        run { local, remote, settings in
            await ConfigSync.push(localText: local, settings: settings, remote: remote)
        }
    }

    private func run(
        _ step: @escaping @Sendable (String, any ConfigSyncRemote, ConfigSyncSettings) async -> (
            outcome: ConfigSyncOutcome, settings: ConfigSyncSettings
        )
    ) {
        guard case .ready(let profile) = target, let local = app.configFileText() else { return }
        isBusy = true
        let before = settings
        Task {
            let result: (outcome: ConfigSyncOutcome, settings: ConfigSyncSettings)
            switch await makeRemote(profile: profile) {
            case .failure(let failure):
                result = (.unreachable(failure), before)
            case .success(let remote):
                result = await step(local, remote, before)
            }
            isBusy = false
            lastCheck = Date()
            // The target may have been changed while the step ran: then its result is void.
            guard settings.profileID == before.profileID, settings.remotePath == before.remotePath, settings.enabled
            else { return }
            var new = result.settings
            new.enabled = settings.enabled
            update(new)
            outcome = result.outcome
        }
    }

    /// The profile's SSH sign-in, without prompts: its key, else a password that is saved
    /// or was typed in this run of the app. Host keys: known ones only; a changed key fails.
    private func makeRemote(profile: Profile) async -> Result<SSHConfigSyncRemote, ConfigSyncFailure> {
        let plan = ProfileConnectionPlan(profile: profile)
        let flag = ConfigSyncPasswordFlag()
        let remembered = app.sessions.rememberedPassword(forProfileID: plan.profileID)
        let passwords = app.passwords
        let provider = SSHPasswordProvider {
            if let remembered { return remembered }
            if let saved = try? await passwords.password(forProfileID: plan.profileID) { return saved }
            flag.setMissing()
            return nil
        }
        let config: SSHConnectionConfig
        do {
            config = try await ProfileConnector.connectionConfig(for: plan, keyStore: app.keyStore, password: provider)
        } catch {
            return .failure(.keyUnavailable(error.userMessage))
        }
        let verifier = TrustOnFirstUseVerifier(store: app.knownHosts, decideUnknownHost: nil)
        return .success(
            SSHConfigSyncRemote(config: config, hostKeyVerifier: verifier, path: settings.remotePath, passwordFlag: flag))
    }

    // MARK: The user's decisions

    /// "Apply" on the review, and "Use host version" on a conflict: the host's config goes
    /// through the app's normal save (validation, config.toml.bak, Keychain backup, live
    /// refresh of open sessions). Only then do both sides count as agreed.
    func applyHostVersion() {
        let remoteText: String
        let configuration: Configuration
        switch outcome {
        case .review(let review):
            // The review compared with the config as it was. If the phone's config changed
            // since (a save in the last moments), this is a conflict: look again first.
            guard let local = app.configFileText(), ConfigDigest.semantic(local) == settings.lastSyncedHash else {
                check(manual: true)
                return
            }
            (remoteText, configuration) = (review.remoteText, review.configuration)
        case .conflict(let conflict): (remoteText, configuration) = (conflict.remoteText, conflict.configuration)
        default: return
        }
        app.apply(configuration) { [weak self] saved in
            guard let self, saved else { return }
            self.update(ConfigSync.accepted(remoteText: remoteText, settings: self.settings))
            self.outcome = .inSync
        }
    }

    /// "Keep both": the host's version becomes a file next to config.toml, to be merged
    /// with Import. Nothing is sent and nothing is applied.
    func saveHostVersionAsFile() -> String? {
        guard case .conflict(let conflict) = outcome else { return nil }
        return app.writeDocument(named: Self.hostVersionFileName, contents: conflict.remoteText) ? conflict.remoteText : nil
    }

    // MARK: Texts to copy

    var agentInstructions: String { ConfigAgentInstructions.text(remotePath: settings.remotePath) }

    func copy(_ text: String) {
        UIPasteboard.general.string = text
    }
}
#endif
