#if canImport(UIKit)
import Foundation
import KeyStore
import MoshammerConfig
import SessionKit
import SwiftUI
import Transport

/// A message for an alert.
struct Notice: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
}

/// App-wide state: the config file, the key store, known hosts, saved passwords, the app
/// lock, and the live sessions (`sessions`).
@MainActor
final class AppModel: ObservableObject {
    enum ConfigState: Equatable {
        case loading
        case ready
        /// `config.toml` exists but cannot be used. The file is left untouched.
        case failed(ConfigFailure)
        /// No `config.toml`, but a copy in the Keychain from an earlier installation: the
        /// user chooses between restoring it and starting fresh (ADR 0017).
        case restorePrompt(RestorePrompt)
    }

    struct RestorePrompt: Equatable {
        var metadata: ConfigBackupMetadata
        /// Whether the copy loads in this version of the app.
        var check: ConfigBackupPlanner.RestoreCheck
    }

    struct ConfigFailure: Equatable {
        var summary: String
        var issues: [ConfigIssue]
    }

    private struct PendingSave {
        var configuration: Configuration
        var completion: ((Bool) -> Void)?
    }

    @Published private(set) var configState = ConfigState.loading
    /// The first launch's setup (ADR 0029) is still to be chosen: the first config was
    /// written with the defaults, and the setup screen comes before the home screen. Kept
    /// across launches until a setup is chosen.
    @Published private(set) var setupPending = UserDefaults.standard.bool(forKey: AppModel.setupPendingKey)
    @Published private(set) var configuration = Presets.defaultConfiguration
    /// Non-fatal issues of the loaded file (unknown keys and the like).
    @Published private(set) var configWarnings: [ConfigIssue] = []
    /// The built-in defaults are open over a broken file: nothing is saved.
    @Published private(set) var isReadOnly = false
    @Published private(set) var keys: [SSHKeyMetadata] = []
    @Published private(set) var keysError: String?
    @Published var notice: Notice?
    /// A save is waiting for the "comments will be lost" confirmation (ADR 0004).
    @Published var commentWarningShown = false

    /// What is known about the config copy in the Keychain (ADR 0017); `nil` = none.
    @Published private(set) var backupMetadata: ConfigBackupMetadata?
    /// Why the last backup was not written (too large, Keychain failure).
    @Published private(set) var backupNote: String?

    let lock: AppLockController
    /// Walking mode's start screen and the walk that is on (ADR 0023).
    let walking = WalkingPresenter()
    let keyStore: StorageBackedKeyStore
    let knownHosts: FileKnownHostsStore
    let passwords: ProfilePasswordStore
    /// The app's Documents folder, shown in the Files app (On My iPhone › Moshammer).
    let configDirectory: URL
    let secureEnclaveAvailable = SecureEnclaveBackend.isAvailable
    /// The live sessions (PLAN M5). Set at the end of `init`.
    private(set) var sessions: SessionManager!
    /// The optional sync of config.toml with a file on a host (ADR 0017). Set at the end of `init`.
    private(set) var sync: ConfigSyncController!
    private let backupStore = ConfigBackupStore(
        storage: KeychainSecretStorage(
            service: ConfigBackupStore.keychainService, accessible: .afterFirstUnlock))
    /// The copy the restore screen is about.
    private var offeredBackup: ConfigBackupStore.Backup?
    /// Backups are written one after the other.
    private var backupTask: Task<Void, Never>?
    private var backgroundObserver: (any NSObjectProtocol)?

    private let configStore: ConfigStore
    private let defaults = UserDefaults.standard
    /// The file's text as last read or written by us; a different text on disk is a hand edit.
    private var lastText: String?
    private var hasComments = false
    private var pendingSave: PendingSave?
    private var activeObserver: (any NSObjectProtocol)?

    private static let spikeMigratedKey = "m2.spikeMigrated"
    private static let setupPendingKey = "setup.pending"
    /// "Start fresh" was chosen on the restore screen: the old Keychain copy stays until the
    /// first save (`ConfigBackupPlanner.mayStore`).
    private static let backupHeldKey = "configBackup.heldAfterStartFresh"

    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(marketing) (\(build))"
    }

    init() {
        let files = FileManager.default
        let support =
            files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? files.temporaryDirectory
        configDirectory = files.urls(for: .documentDirectory, in: .userDomainMask).first ?? support
        Self.protectSupportFiles(in: support)
        // A share sheet that was up when the app was ended left its file behind.
        ExportFile.removeAll()
        let store = ConfigStore(storage: FileConfigStorage(directory: configDirectory))
        configStore = store
        // Same Keychain service and accounts as the M1 spike, so its key stays usable.
        keyStore = StorageBackedKeyStore(storage: KeychainSecretStorage(), secureEnclave: SecureEnclaveBackend())
        // Same file as the M1 spike.
        knownHosts = FileKnownHostsStore(fileURL: support.appending(path: "known_hosts.json"))
        passwords = ProfilePasswordStore(
            storage: KeychainSecretStorage(service: ProfilePasswordStore.keychainService))

        // The config is read before the first frame, so the lock starts with the user's settings.
        var initial: (text: String, result: Result<LoadedConfig, ConfigError>)?
        var storageFailure: String?
        do {
            if let text = try store.storage.read(store.fileName) {
                initial = (text, Self.decode(text))
            }
        } catch {
            storageFailure = "\(error.localizedDescription)"
        }
        let app = (try? initial?.result.get())?.configuration.app ?? AppSettings()
        lock = AppLockController(settings: Self.lockSettings(app))

        if let storageFailure {
            configState = .failed(
                ConfigFailure(summary: "config.toml could not be read: \(storageFailure)", issues: []))
        } else if let initial {
            lastText = initial.text
            adopt(initial.result)
        }
        let needsFirstConfig = initial == nil && storageFailure == nil

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChangedOutside() }
        }

        sessions = SessionManager(app: self, supportDirectory: support)
        // Sessions that were live when iOS ended the app come back (ADR 0010).
        if configState == .ready { sessions.restoreIfNeeded() }

        sync = ConfigSyncController(app: self, supportDirectory: support)
        // New known hosts reach the backup when the app leaves the foreground.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.configState == .ready, !self.isReadOnly else { return }
                self.backUp(self.configuration, isSave: false)
            }
        }

        Task {
            await refreshKeys()
            if needsFirstConfig {
                // A reinstalled app: the Keychain still has the last config (ADR 0017).
                let backup = await backupStore.load()
                if let backup,
                    case .offerRestore(let metadata) = ConfigBackupPlanner.launchDecision(
                        configFileExists: false, backup: backup.metadata)
                {
                    offeredBackup = backup
                    backupMetadata = metadata
                    configState = .restorePrompt(
                        RestorePrompt(metadata: metadata, check: ConfigBackupPlanner.check(backup.text)))
                } else {
                    createFirstConfig()
                }
            } else {
                backupMetadata = await backupStore.metadata()
            }
        }
    }

    var configFileURL: URL { configDirectory.appending(path: configStore.fileName) }

    /// File protection for Application Support (known hosts, `sessions.json`): encrypted
    /// with a key that is available from the first unlock after a boot. That is iOS's
    /// default for app files; it is set here so that it does not depend on a default. Not
    /// the stricter "complete" class: `sessions.json` is written when the app goes to the
    /// background, which can be moments after the device locked. Neither file holds a
    /// secret (host names, public host keys, profile ids, Zellij session names). The class
    /// is set on the folder, which new files inherit, and on the files that exist.
    ///
    /// config.toml (Documents) keeps the default class as well: the Files app must be able
    /// to open it.
    private static func protectSupportFiles(in directory: URL) {
        let files = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        try? files.setAttributes(protection, ofItemAtPath: directory.path)
        for name in ["known_hosts.json", "sessions.json"] {
            let path = directory.appending(path: name).path
            if files.fileExists(atPath: path) { try? files.setAttributes(protection, ofItemAtPath: path) }
        }
    }

    // MARK: Config: loading

    private static func lockSettings(_ app: AppSettings) -> AppLockSettings {
        AppLockSettings(enabled: app.lockEnabled, timeoutSeconds: app.lockTimeoutSeconds)
    }

    private static func decode(_ text: String) -> Result<LoadedConfig, ConfigError> {
        do {
            return .success(try ConfigCodec.decode(text))
        } catch {
            return .failure(error)
        }
    }

    private func adopt(_ result: Result<LoadedConfig, ConfigError>) {
        switch result {
        case .success(let loaded):
            configuration = loaded.configuration
            configWarnings = loaded.warnings
            hasComments = loaded.hasComments
            isReadOnly = false
            configState = .ready
            lock.update(settings: Self.lockSettings(loaded.configuration.app))
            // Open sessions follow the file (ADR 0013). On a failure (below) they are not
            // told anything and stay on the last good config.
            sessions?.configurationChanged()
            sessions?.restoreIfNeeded()
            // An accepted load of a valid file is backed up, and may have to go to the sync host.
            backUp(loaded.configuration, isSave: false)
            sync?.localConfigChanged()
        case .failure(let error):
            let failure: ConfigFailure
            if case .invalid(let issues) = error {
                failure = ConfigFailure(summary: "config.toml has problems that must be fixed first.", issues: issues)
            } else {
                failure = ConfigFailure(summary: error.description, issues: [])
            }
            configState = .failed(failure)
        }
    }

    /// Reads the file again (the Retry button, and after hand edits).
    func reloadConfig() {
        do {
            guard let text = try configStore.storage.read(configStore.fileName) else {
                // The file is gone: the next save writes it again.
                lastText = nil
                hasComments = false
                isReadOnly = false
                configState = .ready
                return
            }
            lastText = text
            adopt(Self.decode(text))
        } catch {
            configState = .failed(
                ConfigFailure(summary: "config.toml could not be read: \(error.localizedDescription)", issues: []))
        }
    }

    /// "Open defaults (file untouched)": run with the built-in defaults. Nothing can be saved in
    /// this state, so the broken file is never overwritten.
    func openDefaults() {
        configuration = Presets.defaultConfiguration
        configWarnings = []
        isReadOnly = true
        configState = .ready
        lock.update(settings: Self.lockSettings(configuration.app))
        sessions?.restoreIfNeeded()
    }

    /// Picks up hand edits made in the Files app: when the app becomes active (also with
    /// the terminal on screen), and when the home screen is shown. Skipped while a save is
    /// waiting for confirmation.
    ///
    /// - A valid file is adopted, and the open sessions take over what changed for them
    ///   (`SessionManager.configurationChanged`).
    /// - A file with errors disturbs no session: `configuration` stays the last good one,
    ///   nothing is refreshed, and the terminal says so in a toast. The home screen then
    ///   shows the errors with Retry / Open defaults, as it always did.
    func reloadIfChangedOutside() {
        guard pendingSave == nil, configState != .loading else { return }
        guard let text = try? configStore.storage.read(configStore.fileName), text != lastText else { return }
        lastText = text
        let result = Self.decode(text)
        adopt(result)
        if case .failure = result, sessions?.isTerminalShown == true {
            sessions?.toast("config.toml has errors and was not loaded.\nOpen sessions keep their settings.")
        }
    }

    /// First launch without a config file: write the defaults, so the file shows up in the
    /// Files app. An installation that ran the M1 spike gets the spike's host as its first
    /// profile (once).
    private func createFirstConfig() {
        var first = Presets.defaultConfiguration
        if !defaults.bool(forKey: Self.spikeMigratedKey) {
            let spike = SpikeSettings(read: { [defaults] in defaults.string(forKey: $0) })
            let appKey = keys.first { $0.type == .ed25519 && $0.name == SpikeSettings.appKeyName }
            if let migrated = SpikeMigration.initialConfiguration(spike: spike, appKeyID: appKey?.id) {
                first = migrated
            }
            defaults.set(true, forKey: Self.spikeMigratedKey)
        }
        configuration = first
        configWarnings = []
        hasComments = false
        setupPending = true
        defaults.set(true, forKey: Self.setupPendingKey)
        configState = .ready
        do {
            try configStore.save(first)
        } catch {
            notice = Notice(title: "Config not written", message: error.description)
        }
        lastText = try? configStore.storage.read(configStore.fileName)
        lock.update(settings: Self.lockSettings(first.app))
        sessions?.restoreIfNeeded()
        backUp(first, isSave: false)
    }

    /// The setup screen's choice: `[new_hosts]`, and the presets it names, are saved; the
    /// home screen follows. Stays on the setup screen when the save fails (the notice says why).
    func finishSetup(_ setup: HostSetup) {
        apply(setup.applied(to: configuration)) { [weak self] saved in
            guard let self, saved else { return }
            self.setupPending = false
            self.defaults.set(false, forKey: Self.setupPendingKey)
        }
    }

    // MARK: Config: backup in the Keychain (ADR 0017)

    /// Stores the canonical TOML of `configuration` (and the known hosts, which are public
    /// data) in the Keychain, where it survives deleting the app. Never logs the content.
    private func backUp(_ configuration: Configuration, isSave: Bool) {
        guard ConfigBackupPlanner.mayStore(held: defaults.bool(forKey: Self.backupHeldKey), isSave: isSave) else { return }
        if isSave { defaults.set(false, forKey: Self.backupHeldKey) }
        let text = ConfigCodec.encode(configuration)
        let previous = backupTask
        let version = Self.versionText
        backupTask = Task { [backupStore, knownHosts] in
            await previous?.value
            let hosts = try? await knownHosts.backupData()
            do {
                switch try await backupStore.store(
                    text: text, configuration: configuration, appVersion: version, knownHosts: hosts)
                {
                case .stored(let metadata), .unchanged(let metadata):
                    self.backupMetadata = metadata
                    self.backupNote = nil
                case .tooLarge(let bytes):
                    self.backupNote =
                        "The config has \(bytes / 1024) KB, more than a backup holds (\(ConfigBackupPlanner.maxBytes / 1024) KB). The Keychain still has the last smaller version."
                }
            } catch {
                self.backupNote = "The backup could not be written to the Keychain."
            }
        }
    }

    /// The restore screen's "Restore": the copy becomes config.toml through the normal
    /// validated save, the known hosts of that time come back, and the file is loaded.
    func restoreOfferedBackup() {
        guard let backup = offeredBackup, case .valid(let loaded) = ConfigBackupPlanner.check(backup.text) else { return }
        do {
            try configStore.save(loaded.configuration)
        } catch {
            notice = Notice(title: "Not restored", message: error.description)
            return
        }
        offeredBackup = nil
        // The restored config is this installation's first: nothing of the spike is added.
        defaults.set(true, forKey: Self.spikeMigratedKey)
        restoreKnownHosts(backup.knownHosts)
        reloadConfig()
    }

    /// The restore screen's "Start fresh": the defaults, as on a first launch. The Keychain
    /// copy stays until the first save replaces it.
    func startFreshInsteadOfRestoring() {
        offeredBackup = nil
        defaults.set(true, forKey: Self.backupHeldKey)
        createFirstConfig()
    }

    /// Saves the offered (or stored) copy as `config.restored.toml` in the Documents
    /// folder, so that a copy this version cannot load is not lost.
    func saveBackupAsFile(_ text: String? = nil) {
        guard let text = text ?? offeredBackup?.text else { return }
        do {
            try configStore.storage.write(ConfigBackupPlanner.rescueFileName, contents: text)
            notice = Notice(
                title: "Saved",
                message:
                    "The backup is now \(ConfigBackupPlanner.rescueFileName) in the Files app under On My iPhone › Moshammer. Fix it there and import it under Settings › Import and export.")
        } catch {
            notice = Notice(title: "Not saved", message: "The file could not be written.")
        }
    }

    /// The stored copy with the result of validating it, for "Restore backup…" in Settings.
    func loadBackup() async -> (backup: ConfigBackupStore.Backup, check: ConfigBackupPlanner.RestoreCheck)? {
        guard let backup = await backupStore.load() else {
            backupMetadata = nil
            return nil
        }
        return (backup, ConfigBackupPlanner.check(backup.text))
    }

    /// "Restore backup…" after the confirmation: replaces everything through the normal
    /// save (previous file → config.toml.bak, open sessions refresh).
    func restore(_ backup: ConfigBackupStore.Backup, configuration: Configuration) {
        apply(configuration) { [weak self] saved in
            if saved { self?.restoreKnownHosts(backup.knownHosts) }
        }
    }

    private func restoreKnownHosts(_ data: Data?) {
        guard let data else { return }
        // Only hosts this installation does not know yet; a known host keeps its keys.
        Task { [knownHosts] in _ = try? await knownHosts.restoreBackup(data) }
    }

    func deleteBackup() {
        let previous = backupTask
        backupTask = Task { [backupStore] in
            await previous?.value
            do {
                try await backupStore.delete()
                self.backupMetadata = nil
                self.backupNote = nil
            } catch {
                self.notice = Notice(title: "Not deleted", message: "The backup could not be removed from the Keychain.")
            }
        }
    }

    /// config.toml as it is on disk, for the sync; `nil` while it cannot be used.
    func configFileText() -> String? {
        guard configState == .ready, !isReadOnly else { return nil }
        return try? configStore.storage.read(configStore.fileName)
    }

    /// Writes `text` next to config.toml (the host's version, kept for a merge).
    func writeDocument(named name: String, contents: String) -> Bool {
        (try? configStore.storage.write(name, contents: contents)) != nil
    }

    // MARK: Config: saving

    /// Saves a changed configuration to `config.toml` (previous file → `config.toml.bak`).
    /// `completion` gets `true` once it is on disk. The first save over a file with comments
    /// asks first, because comments are lost (ADR 0004).
    func apply(_ new: Configuration, completion: ((Bool) -> Void)? = nil) {
        guard new != configuration else {
            completion?(true)
            return
        }
        if isReadOnly {
            notice = Notice(
                title: "Not saved",
                message:
                    "The built-in defaults are open because config.toml has errors. Fix the file, then use Retry in Settings; until then changes cannot be saved."
            )
            completion?(false)
            return
        }
        if case .failed = configState {
            // A save from a running session ("Always for this host", the voice language, a
            // theme) while the file on disk has errors: writing now would replace the user's
            // file with the last good config.
            notice = Notice(
                title: "Not saved",
                message: "config.toml has errors. Fix the file (the home screen lists them), then try again.")
            completion?(false)
            return
        }
        if let text = try? configStore.storage.read(configStore.fileName), text != lastText {
            lastText = text
            adopt(Self.decode(text))
            notice = Notice(
                title: "Config file changed",
                message: "config.toml was edited outside the app and has been loaded again. Please repeat your change.")
            completion?(false)
            return
        }
        if hasComments {
            pendingSave?.completion?(false)
            pendingSave = PendingSave(configuration: new, completion: completion)
            commentWarningShown = true
            return
        }
        commit(new, completion: completion)
    }

    func confirmPendingSave() {
        guard let pending = pendingSave else { return }
        pendingSave = nil
        commit(pending.configuration, completion: pending.completion)
    }

    func cancelPendingSave() {
        pendingSave?.completion?(false)
        pendingSave = nil
    }

    private func commit(_ new: Configuration, completion: ((Bool) -> Void)?) {
        do {
            try configStore.save(new)
        } catch {
            notice = Notice(title: "Not saved", message: error.description)
            completion?(false)
            return
        }
        lastText = try? configStore.storage.read(configStore.fileName)
        hasComments = false
        // A saved password goes with its profile: deleted hosts, and hosts that "Replace
        // everything" dropped (PLAN M10). Hand edits of config.toml are not followed.
        let orphans = ProfilePasswordStore.orphanedProfileIDs(
            before: configuration.profiles.map(\.id), after: new.profiles.map(\.id))
        configuration = new
        configWarnings = new.validate().filter { $0.severity == .warning }
        lock.update(settings: Self.lockSettings(new.app))
        // Every open session takes over what changed for it (ADR 0013).
        sessions?.configurationChanged()
        backUp(new, isSave: true)
        sync?.localConfigChanged()
        if !orphans.isEmpty {
            sessions?.forgetPasswords(forProfileIDs: orphans)
            Task { [passwords] in await passwords.deletePasswords(forProfileIDs: orphans) }
        }
        completion?(true)
    }

    // MARK: Profiles

    func deleteProfile(id: String) {
        var new = configuration
        new.profiles.removeAll { $0.id == id }
        if new.app.defaultProfile == id { new.app.defaultProfile = nil }
        // Its saved password goes with it (`commit`).
        apply(new)
    }

    func duplicateProfile(id: String) {
        guard let profile = configuration.profile(id: id) else { return }
        var new = configuration
        new.profiles.append(ProfileNaming.duplicate(profile, in: configuration))
        apply(new)
    }

    func profiles(using key: SSHKeyID) -> [Profile] {
        configuration.profiles.filter { $0.sshKey == key.rawValue }
    }

    func key(id: String?) -> SSHKeyMetadata? {
        guard let id else { return nil }
        return keys.first { $0.id.rawValue == id }
    }

    // MARK: Keys

    func refreshKeys() async {
        do {
            keys = try await keyStore.list()
            keysError = nil
        } catch {
            keysError = "\(error)"
        }
    }

    /// A name for a new key that no stored key has yet.
    func suggestedKeyName(_ base: String) -> String {
        ProfileNaming.uniqueID(base, existing: keys.map(\.name))
    }

    func generateKey(type: SSHKeyType, name: String) async throws -> SSHKeyMetadata {
        let key = try await keyStore.generate(type: type, name: name)
        await refreshKeys()
        return key
    }

    func importKey(text: String, passphrase: String?, name: String?) async throws -> SSHKeyMetadata {
        let key = try await keyStore.importOpenSSHPrivateKey(text, passphrase: passphrase, name: name)
        await refreshKeys()
        return key
    }

    func renameKey(_ id: SSHKeyID, to name: String) async {
        do {
            _ = try await keyStore.rename(id, to: name)
        } catch {
            notice = Notice(title: "Not renamed", message: "\(error)")
        }
        await refreshKeys()
    }

    /// Deletes a key. Profiles that used it are switched to password sign-in first, so the
    /// config never points at a key that is gone.
    func deleteKey(_ id: SSHKeyID) {
        var new = configuration
        for index in new.profiles.indices where new.profiles[index].sshKey == id.rawValue {
            new.profiles[index].sshKey = nil
        }
        let remove = { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.keyStore.delete(id)
                } catch {
                    self.notice = Notice(title: "Not deleted", message: "\(error)")
                }
                await self.refreshKeys()
            }
        }
        if new == configuration || isReadOnly {
            remove()
        } else {
            apply(new) { saved in
                if saved { remove() }
            }
        }
    }
}
#endif
