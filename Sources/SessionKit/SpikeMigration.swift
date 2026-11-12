import KeyStore
import MoshammerConfig

/// The connect form of the M1 spike, as it was kept in UserDefaults.
public struct SpikeSettings: Equatable, Sendable {
    /// The UserDefaults keys were `keyPrefix` + `host`, `port`, `user`, `startupCommand`, `authMode`.
    public static let keyPrefix = "spike.connect."
    public static let keys = ["host", "port", "user", "startupCommand", "authMode", "dockerHost"]
    /// The name of the key the spike generated on first launch.
    public static let appKeyName = "moshammer-iphone"

    public var host: String
    public var port: String
    public var user: String
    public var startupCommand: String
    /// `"key"` (the app key) or `"password"`.
    public var authMode: String

    public init(host: String, port: String = "22", user: String, startupCommand: String = "", authMode: String = "key") {
        self.host = host
        self.port = port
        self.user = user
        self.startupCommand = startupCommand
        self.authMode = authMode
    }

    /// Reads the spike's values through `read` (UserDefaults in the app). `nil` when the spike
    /// never stored a usable host and user.
    public init?(read: (String) -> String?) {
        let host = (read(Self.keyPrefix + "host") ?? "").trimmed
        let user = (read(Self.keyPrefix + "user") ?? "").trimmed
        guard !host.isEmpty, !user.isEmpty else { return nil }
        self.init(
            host: host, port: read(Self.keyPrefix + "port") ?? "22", user: user,
            startupCommand: read(Self.keyPrefix + "startupCommand") ?? "",
            authMode: read(Self.keyPrefix + "authMode") ?? "key")
    }
}

/// One-time step from the M1 spike to config-backed profiles: when there is no config file yet
/// and the spike had a host, that host becomes the first profile.
public enum SpikeMigration {
    /// The profile for the spike's host.
    ///
    /// - The startup command is taken as it was; the spike's empty field meant a plain shell.
    /// - `appKeyID` is the spike's app key, used when the spike was in key mode.
    /// - An unusable port falls back to 22.
    public static func profile(from spike: SpikeSettings, appKeyID: SSHKeyID?, existingIDs: [String] = []) -> Profile {
        let port = Int(spike.port.trimmed).flatMap { (1...65535).contains($0) ? $0 : nil } ?? 22
        let id = ProfileNaming.uniqueID(ProfileNaming.slug(spike.host), existing: existingIDs)
        return Profile(
            id: id, name: spike.host, host: spike.host, port: port, user: spike.user,
            sshKey: spike.authMode == "password" ? nil : appKeyID?.rawValue,
            startupCommand: spike.startupCommand.trimmed)
    }

    /// The first configuration of an installation that ran the spike: the defaults plus the
    /// spike's host. `nil` when there is nothing to migrate.
    public static func initialConfiguration(spike: SpikeSettings?, appKeyID: SSHKeyID?) -> Configuration? {
        guard let spike else { return nil }
        var configuration = Presets.defaultConfiguration
        configuration.profiles = [profile(from: spike, appKeyID: appKeyID)]
        return configuration
    }
}

extension String {
    fileprivate var trimmed: String {
        var view = self[...]
        while let first = view.first, first.isWhitespace { view = view.dropFirst() }
        while let last = view.last, last.isWhitespace { view = view.dropLast() }
        return String(view)
    }
}
