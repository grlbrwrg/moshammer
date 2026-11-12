import Crypto
import Foundation
import MoshammerConfig
import Transport

// Config sync with a file on one of the user's hosts (ADR 0017). Everything here is pure:
// what is stored about the sync, how the remote path and the remote commands are built,
// and how the three versions (phone, host, last synced) are compared. The SSH part is
// `SSHConfigSyncRemote`; the steps are `ConfigSync`.

/// The identity of a config text.
public enum ConfigDigest {
    /// SHA-256 of the exact bytes, as lowercase hex.
    public static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// What the sync compares: for a valid config the hash of its canonical form (what the
    /// app would write), so that comments, key order and spacing on the host do not count as
    /// a change and a hand-kept file keeps its comments until the phone changes something.
    /// For a text that does not load, the hash of the bytes, marked so it can never equal
    /// the hash of a valid config.
    public static func semantic(_ text: String) -> String {
        if let loaded = try? ConfigCodec.decode(text) {
            return "sha256:" + sha256(ConfigCodec.encode(loaded.configuration))
        }
        return "invalid-sha256:" + sha256(text)
    }
}

/// What the app remembers about the sync. Stored in a file of its own in Application
/// Support, **not** in config.toml: a config pulled from the host can therefore neither
/// switch the sync on nor point it at another host or path.
public struct ConfigSyncSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// The host profile whose SSH sign-in is used.
    public var profileID: String?
    /// `user@host:port` of that profile when the user chose or confirmed it. A profile whose
    /// address was changed since (by a pulled config, or by hand) is not used until the
    /// user confirms it again.
    public var endpoint: String?
    public var remotePath: String
    /// `ConfigDigest.semantic` of the content both sides last agreed on.
    public var lastSyncedHash: String?
    /// That content, to show both sides' changes when they diverge. No secrets: it is a config.
    public var lastSyncedText: String?
    /// A change on the phone has not reached the host yet (it was unreachable).
    public var pendingPush: Bool
    public var lastSyncedAt: Date?

    public init(enabled: Bool = false, profileID: String? = nil, endpoint: String? = nil,
                remotePath: String = ConfigSyncPath.defaultPath, lastSyncedHash: String? = nil,
                lastSyncedText: String? = nil, pendingPush: Bool = false, lastSyncedAt: Date? = nil) {
        self.enabled = enabled
        self.profileID = profileID
        self.endpoint = endpoint
        self.remotePath = remotePath
        self.lastSyncedHash = lastSyncedHash
        self.lastSyncedText = lastSyncedText
        self.pendingPush = pendingPush
        self.lastSyncedAt = lastSyncedAt
    }

    /// Chooses the host and path. The sync history belongs to the old target and is dropped.
    public mutating func setTarget(profile: Profile, remotePath: String) {
        let endpoint = ProfileConnectionPlan(profile: profile).endpoint
        if profileID != profile.id || self.endpoint != endpoint || self.remotePath != remotePath {
            lastSyncedHash = nil
            lastSyncedText = nil
            lastSyncedAt = nil
            pendingPush = false
        }
        profileID = profile.id
        self.endpoint = endpoint
        self.remotePath = remotePath
    }

    /// Both sides now hold `text` (in meaning; see `ConfigDigest.semantic`).
    public mutating func markSynced(text: String, now: Date) {
        lastSyncedHash = ConfigDigest.semantic(text)
        lastSyncedText = text
        lastSyncedAt = now
        pendingPush = false
    }

    public var isConfigured: Bool { profileID != nil && ConfigSyncPath.validate(remotePath).isSuccess }
}

extension Result {
    fileprivate var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// The sync settings in one JSON file.
public struct ConfigSyncSettingsStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The stored settings; the defaults (sync off) when there is no file or it is unreadable.
    public func load() -> ConfigSyncSettings {
        guard let data = try? Data(contentsOf: fileURL) else { return ConfigSyncSettings() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ConfigSyncSettings.self, from: data)) ?? ConfigSyncSettings()
    }

    public func save(_ settings: ConfigSyncSettings) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(settings).write(to: fileURL, options: .atomic)
    }
}

/// Which host the sync talks to, given the settings and the current config.
public enum ConfigSyncTarget: Equatable, Sendable {
    case notConfigured
    case ready(Profile)
    /// The chosen profile is no longer in the config.
    case profileMissing(String)
    /// The chosen profile now points somewhere else than when it was chosen.
    case endpointChanged(Profile, was: String, now: String)

    public static func resolve(settings: ConfigSyncSettings, configuration: Configuration) -> ConfigSyncTarget {
        guard let id = settings.profileID else { return .notConfigured }
        guard let profile = configuration.profile(id: id) else { return .profileMissing(id) }
        let now = ProfileConnectionPlan(profile: profile).endpoint
        if let was = settings.endpoint, was != now { return .endpointChanged(profile, was: was, now: now) }
        return .ready(profile)
    }
}

/// The path of the config file on the host.
public enum ConfigSyncPath {
    public static let defaultPath = ConfigAgentInstructions.defaultPath
    public static let maxBytes = 1024

    public enum Problem: Error, Equatable, Sendable {
        case empty
        case notAbsolute
        case controlCharacter
        case backslash
        case directory
        case tooLong

        public var userMessage: String {
            switch self {
            case .empty: "Enter the path of the file on the host."
            case .notAbsolute: "The path must start with “~/” (your home folder) or “/”."
            case .controlCharacter: "The path must not contain control characters or line breaks."
            case .backslash: "The path must not contain a backslash."
            case .directory: "The path must name a file, not a folder."
            case .tooLong: "The path is too long."
            }
        }
    }

    /// Checks a path typed by the user and returns it trimmed. Spaces, quotes and `$` are
    /// fine (the path is quoted for the shell). Refused: control characters and Unicode line
    /// separators, backslashes (fish reads them inside single quotes), relative paths and
    /// `~user/…` (only `~/` is expanded, by us), and a trailing `/`.
    public static func validate(_ raw: String) -> Result<String, Problem> {
        let path = raw.trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return .failure(.empty) }
        for scalar in path.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value) || value == 0x2028 || value == 0x2029 {
                return .failure(.controlCharacter)
            }
        }
        if path.contains("\\") { return .failure(.backslash) }
        guard path.hasPrefix("/") || path.hasPrefix("~/") else { return .failure(.notAbsolute) }
        if path.hasSuffix("/") || path == "~" { return .failure(.directory) }
        if path.utf8.count > maxBytes { return .failure(.tooLong) }
        return .success(path)
    }

    /// The path as one shell word: `'/etc/x'`, or `"$HOME"/'.config/x'` for `~/.config/x`.
    static func shellWord(_ validated: String) -> String {
        if validated.hasPrefix("~/") {
            return "\"$HOME\"/" + SSHShellQuoting.singleQuoted(String(validated.dropFirst(2)))
        }
        return SSHShellQuoting.singleQuoted(validated)
    }
}

/// The commands run on the host, over an exec channel. They run in `sh`, whatever the
/// login shell is. Only config.toml is ever read or written: no keys, passwords or known
/// hosts.
public enum ConfigSyncCommands {
    /// A config is a few KiB. A larger file on the host is refused unread.
    public static let maxBytes = 256 * 1024
    /// Exit statuses of our scripts.
    public static let missingStatus = 44
    public static let notAFileStatus = 45
    public static let writeFailedStatus = 46

    /// Prints the file, at most `maxBytes + 1` bytes (one more than allowed, so that "too
    /// large" can be told from "exactly the limit"). Exits 44 when there is no such file.
    public static func read(path: String) throws(ConfigSyncPath.Problem) -> String {
        let word = ConfigSyncPath.shellWord(try ConfigSyncPath.validate(path).get())
        let script = "P=\(word); [ -e \"$P\" ] || exit \(missingStatus); [ -f \"$P\" ] || exit \(notAFileStatus); "
            + "head -c \(maxBytes + 1) -- \"$P\""
        return wrap(script)
    }

    /// Writes standard input to the file: into a temporary file next to it, then renamed
    /// over it, so a reader never sees half a file. `umask 077` makes a new folder 0700 and
    /// the file 0600.
    public static func write(path: String) throws(ConfigSyncPath.Problem) -> String {
        let word = ConfigSyncPath.shellWord(try ConfigSyncPath.validate(path).get())
        let script = "P=\(word); [ -d \"$P\" ] && exit \(notAFileStatus); umask 077; T=\"$P.tmp.$$\"; "
            + "D=$(dirname -- \"$P\") && mkdir -p -- \"$D\" && cat > \"$T\" && mv -f -- \"$T\" \"$P\" "
            + "|| { rm -f -- \"$T\"; exit \(writeFailedStatus); }"
        return wrap(script)
    }

    static func wrap(_ script: String) -> String {
        "sh -c " + SSHShellQuoting.singleQuoted(script)
    }
}

/// What a read of the remote path found.
public enum ConfigSyncRemoteFile: Equatable, Sendable {
    case missing
    /// More than `ConfigSyncCommands.maxBytes`.
    case tooLarge
    case content(Data)
}

/// Why the host could not be reached or used. Shown as a quiet status line.
public enum ConfigSyncFailure: Error, Equatable, Sendable {
    /// The profile signs in with a password that is neither saved nor in memory.
    case needsSignIn
    /// The host's key was never confirmed (no session was opened to it yet).
    case hostKeyUnconfirmed
    /// The host presents another key than the stored one.
    case hostKeyChanged
    /// The profile's key is missing or unusable.
    case keyUnavailable(String)
    case invalidPath(ConfigSyncPath.Problem)
    /// The path exists on the host and is not a regular file.
    case notAFile
    /// Network problems and everything else; the text has no file content in it.
    case unreachable(String)
    case writeFailed(String)

    public var statusText: String {
        switch self {
        case .needsSignIn: "Needs sign-in: open a session to this host once (or save its password), then check again."
        case .hostKeyUnconfirmed: "This host's key has not been confirmed yet. Open a session to it once, then check again."
        case .hostKeyChanged: "The host's key has changed. Nothing was sent. Check the host under Known hosts."
        case .keyUnavailable(let message): message
        case .invalidPath(let problem): problem.userMessage
        case .notAFile: "The path on the host is a folder or a special file, not a config file."
        case .unreachable(let message): "Host not reachable: \(message)"
        case .writeFailed(let message): "The file could not be written on the host: \(message)"
        }
    }
}

/// A valid config on the host that differs from the phone's, which did not change.
public struct ConfigSyncReview: Equatable, Sendable {
    public var remoteText: String
    public var configuration: Configuration
    /// Unknown keys and the like in the host's file.
    public var warnings: [ConfigIssue]
    /// From the phone's config to the host's: what Apply would change.
    public var changes: ConfigChangeSummary
}

/// The host's file changed and cannot be used. Nothing is applied.
public struct ConfigSyncInvalid: Equatable, Sendable {
    public var summary: String
    /// With paths (`profiles[1].port`), or the line and column for a syntax error.
    public var issues: [ConfigIssue]
    /// The phone's config changed as well since the last sync.
    public var localAlsoChanged: Bool

    /// The problems as a message for whoever edited the file (usually a coding agent on the
    /// host): the file, each problem as `path: message` (a syntax error with line and
    /// column), and what to do next. There is no validator on the host; this is the loop.
    public func copyText(remotePath: String) -> String {
        let errors = issues.filter { $0.severity == .error }
        var lines = ["Moshammer could not load \(remotePath). Nothing was applied."]
        if errors.isEmpty {
            lines.append(summary)
        } else {
            lines.append(errors.count == 1 ? "1 problem:" : "\(errors.count) problems:")
            lines += errors.map { $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)" }
        }
        lines.append(
            "Fix this in the file (paths count from 0 in file order), save it, and tell me; I will tap Check now in Moshammer (Settings › Config sync) to validate it again.")
        return lines.joined(separator: "\n")
    }
}

extension ConfigSyncReview {
    /// The whole change summary as text ("Copy change summary").
    public func copyText(remotePath: String) -> String {
        "Moshammer: changes in \(remotePath) compared with the phone (\(changes.headline); lines with ! are sensitive):\n"
            + changes.rendered(maxLinesPerGroup: .max)
    }
}

/// Both sides changed since the last sync (or were never synced and differ).
public struct ConfigSyncConflict: Equatable, Sendable {
    public var remoteText: String
    public var configuration: Configuration
    public var warnings: [ConfigIssue]
    /// From the last synced version to the host's; `nil` when there is no usable last version.
    public var hostChanges: ConfigChangeSummary?
    /// From the last synced version to the phone's.
    public var phoneChanges: ConfigChangeSummary?
    /// From the phone's config to the host's: what "Use host version" would change.
    public var difference: ConfigChangeSummary
}

/// How the phone's config, the host's file and the last synced version relate.
public enum ConfigSyncSituation: Equatable, Sendable {
    case inSync
    /// Only the phone changed: push.
    case localChanged
    /// Never synced, and the host has no file yet: the user pushes first.
    case needsFirstPush
    /// Synced before, and the file on the host is gone.
    case remoteMissing
    /// Only the host changed, and its file is valid: show it, apply after a tap.
    case review(ConfigSyncReview)
    case remoteInvalid(ConfigSyncInvalid)
    case conflict(ConfigSyncConflict)
}

public enum ConfigSyncPlanner {
    /// Compares the three versions. Pure; never changes anything.
    ///
    /// - Parameter localText: the phone's config.toml, which must be valid (the caller does
    ///   not sync while its own file has errors).
    public static func classify(localText: String, remote: ConfigSyncRemoteFile, settings: ConfigSyncSettings)
        -> ConfigSyncSituation
    {
        let localHash = ConfigDigest.semantic(localText)
        let last = settings.lastSyncedHash
        let localChanged = last != nil && localHash != last

        let data: Data
        switch remote {
        case .missing:
            return last == nil ? .needsFirstPush : .remoteMissing
        case .tooLarge:
            return .remoteInvalid(ConfigSyncInvalid(
                summary: "The file on the host is larger than \(ConfigSyncCommands.maxBytes / 1024) KiB. That is not a Moshammer config; it was not read.",
                issues: [], localAlsoChanged: localChanged))
        case .content(let bytes):
            data = bytes
        }
        if data.count > ConfigSyncCommands.maxBytes { return classify(localText: localText, remote: .tooLarge, settings: settings) }
        guard let remoteText = String(data: data, encoding: .utf8) else {
            return .remoteInvalid(ConfigSyncInvalid(
                summary: "The file on the host is not UTF-8 text.", issues: [], localAlsoChanged: localChanged))
        }

        let remoteHash = ConfigDigest.semantic(remoteText)
        if remoteHash == localHash { return .inSync }
        if let last, remoteHash == last { return .localChanged }

        // The host's file differs from the phone's and from the last synced version.
        let loaded: LoadedConfig
        do {
            loaded = try ConfigCodec.decode(remoteText)
        } catch {
            return .remoteInvalid(invalid(error, localAlsoChanged: localChanged))
        }
        guard let local = try? ConfigCodec.decode(localText).configuration else {
            // Not reachable through the app (it does not sync a broken local file).
            return .remoteInvalid(ConfigSyncInvalid(
                summary: "config.toml on this iPhone has errors; fix it first.", issues: [], localAlsoChanged: true))
        }
        let difference = local.changes(to: loaded.configuration)
        if let last, localHash == last {
            return .review(ConfigSyncReview(
                remoteText: remoteText, configuration: loaded.configuration, warnings: loaded.warnings,
                changes: difference))
        }
        let base = settings.lastSyncedText.flatMap { try? ConfigCodec.decode($0).configuration }
        return .conflict(ConfigSyncConflict(
            remoteText: remoteText, configuration: loaded.configuration, warnings: loaded.warnings,
            hostChanges: base?.changes(to: loaded.configuration), phoneChanges: base?.changes(to: local),
            difference: difference))
    }

    static func invalid(_ error: ConfigError, localAlsoChanged: Bool) -> ConfigSyncInvalid {
        switch error {
        case .syntax(let line, let column, let message):
            return ConfigSyncInvalid(
                summary: "The file on the host is not valid TOML.",
                issues: [ConfigIssue(.error, path: "line \(line), column \(column)", message)],
                localAlsoChanged: localAlsoChanged)
        case .invalid(let issues):
            return ConfigSyncInvalid(
                summary: "The file on the host has problems. Nothing was applied.", issues: issues,
                localAlsoChanged: localAlsoChanged)
        default:
            return ConfigSyncInvalid(summary: error.description, issues: [], localAlsoChanged: localAlsoChanged)
        }
    }
}

/// When the host is asked: at launch and on return to the foreground, at most every few
/// minutes; at once when the user taps "Check now" or a push is still owed.
public enum ConfigSyncSchedule {
    public static let minimumInterval: TimeInterval = 5 * 60
    /// After a save in the app, wait this long for further saves before pushing.
    public static let pushDebounce: Duration = .seconds(2)

    public static func shouldCheck(
        settings: ConfigSyncSettings, lockCovered: Bool, busy: Bool, manual: Bool, lastCheck: Date?, now: Date
    ) -> Bool {
        guard settings.enabled, settings.isConfigured, !busy else { return false }
        if manual { return true }
        // Nothing of the sync happens behind the lock cover; it runs after the unlock.
        if lockCovered { return false }
        if settings.pendingPush { return true }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= minimumInterval
    }
}
