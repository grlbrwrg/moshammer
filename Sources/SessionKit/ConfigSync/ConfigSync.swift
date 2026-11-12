import Foundation
import MoshammerConfig

/// What one sync step ended with. The app turns it into a status line, and into the
/// review, issues or conflict screen where the user decides.
public enum ConfigSyncOutcome: Equatable, Sendable {
    case inSync
    /// The phone's config was written to the host.
    case pushed
    /// The phone's config should go to the host and could not: retried later.
    case pushPending(ConfigSyncFailure)
    case needsFirstPush
    case remoteMissing
    case review(ConfigSyncReview)
    case remoteInvalid(ConfigSyncInvalid)
    case conflict(ConfigSyncConflict)
    /// The host could not be asked. Nothing changed.
    case unreachable(ConfigSyncFailure)
}

/// The sync steps (ADR 0017). Each takes the settings and returns the new ones; none
/// applies a remote config to the phone: that is the user's tap, through the app's normal
/// save path, followed by `accepted`.
public enum ConfigSync {
    /// Reads the host's file and compares. A change on the phone only is pushed when
    /// `autoPush` is set; a change on the host is never applied here.
    public static func check(
        localText: String, settings: ConfigSyncSettings, remote: any ConfigSyncRemote, autoPush: Bool = true,
        now: Date = Date()
    ) async -> (outcome: ConfigSyncOutcome, settings: ConfigSyncSettings) {
        var settings = settings
        let file: ConfigSyncRemoteFile
        do {
            file = try await remote.read()
        } catch {
            // A change that is waiting on the phone is owed to the host.
            if let last = settings.lastSyncedHash, ConfigDigest.semantic(localText) != last {
                settings.pendingPush = true
            }
            return (.unreachable(error), settings)
        }
        switch ConfigSyncPlanner.classify(localText: localText, remote: file, settings: settings) {
        case .inSync:
            // Also the first contact with a host that already has the same config.
            if settings.lastSyncedHash != ConfigDigest.semantic(localText) || settings.lastSyncedText == nil {
                settings.markSynced(text: localText, now: now)
            }
            settings.pendingPush = false
            return (.inSync, settings)
        case .localChanged:
            guard autoPush else {
                settings.pendingPush = true
                return (.pushPending(.unreachable("waiting to be sent")), settings)
            }
            return await write(localText: localText, settings: settings, remote: remote, now: now)
        case .needsFirstPush:
            return (.needsFirstPush, settings)
        case .remoteMissing:
            return (.remoteMissing, settings)
        case .review(let review):
            settings.pendingPush = false
            return (.review(review), settings)
        case .remoteInvalid(let invalid):
            return (.remoteInvalid(invalid), settings)
        case .conflict(let conflict):
            return (.conflict(conflict), settings)
        }
    }

    /// Writes the phone's config to the host, whatever is there: the first push, "Use phone
    /// version (overwrite host)", and pushing over a missing or broken file.
    public static func push(
        localText: String, settings: ConfigSyncSettings, remote: any ConfigSyncRemote, now: Date = Date()
    ) async -> (outcome: ConfigSyncOutcome, settings: ConfigSyncSettings) {
        await write(localText: localText, settings: settings, remote: remote, now: now)
    }

    /// The user applied the host's version and the app saved it: both sides agree on it.
    public static func accepted(remoteText: String, settings: ConfigSyncSettings, now: Date = Date()) -> ConfigSyncSettings {
        var settings = settings
        settings.markSynced(text: remoteText, now: now)
        return settings
    }

    private static func write(
        localText: String, settings: ConfigSyncSettings, remote: any ConfigSyncRemote, now: Date
    ) async -> (outcome: ConfigSyncOutcome, settings: ConfigSyncSettings) {
        var settings = settings
        guard localText.utf8.count <= ConfigSyncCommands.maxBytes else {
            return (.pushPending(.writeFailed("the config is larger than \(ConfigSyncCommands.maxBytes / 1024) KiB")), settings)
        }
        do {
            try await remote.write(Data(localText.utf8))
        } catch {
            settings.pendingPush = true
            return (.pushPending(error), settings)
        }
        settings.markSynced(text: localText, now: now)
        return (.pushed, settings)
    }
}

extension ConfigSyncOutcome {
    /// The result of "Check now": the phone is the validator of the host's file, so every
    /// check says whether that file is valid.
    public var checkResultText: String {
        switch self {
        case .inSync: return "Valid — no changes"
        case .pushed: return "Valid — the phone's changes were sent to the host"
        case .pushPending(let failure): return "Pending push — \(failure.statusText)"
        case .needsFirstPush: return "No file on the host yet. Push the current config first."
        case .remoteMissing: return "The file on the host is gone. Push the current config to create it again."
        case .review(let review):
            let n = review.changes.lineCount
            return "Valid — \(n == 1 ? "1 change" : "\(n) changes") to review"
        case .remoteInvalid(let invalid):
            let n = invalid.issues.filter { $0.severity == .error }.count
            return n == 0 ? "Not valid — \(invalid.summary)" : "Not valid — \(n == 1 ? "1 problem" : "\(n) problems"); nothing was applied"
        case .conflict: return "Valid, but the phone's config changed too — choose which version to keep"
        case .unreachable(let failure): return failure.statusText
        }
    }

    /// Something waits for the user's decision (the indicator on the home screen).
    public var needsAttention: Bool {
        switch self {
        case .review, .remoteInvalid, .conflict: true
        default: false
        }
    }
}
