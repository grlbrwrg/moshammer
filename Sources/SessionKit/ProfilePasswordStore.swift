import Foundation
import KeyStore

/// Saved login passwords, one per host profile, for profiles where the user chose "Save in
/// Keychain". Nothing is stored otherwise.
///
/// The app backs this with its own Keychain service (`keychainService`), separate from the
/// SSH keys' service; in addition every account name carries `accountPrefix`, so the entries
/// could not collide with key store accounts (`index.v1`, `key.<id>`) even in shared storage.
public struct ProfilePasswordStore: Sendable {
    /// The Keychain service of the app's password items.
    public static let keychainService = "com.grlbrwrg.moshammer.passwords"
    public static let accountPrefix = "profile-password."

    public static func account(forProfileID id: String) -> String { accountPrefix + id }

    private let storage: any SecretStorage

    public init(storage: any SecretStorage) {
        self.storage = storage
    }

    public func password(forProfileID id: String) async throws -> String? {
        guard let data = try await storage.data(for: Self.account(forProfileID: id)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func hasPassword(forProfileID id: String) async -> Bool {
        (try? await storage.data(for: Self.account(forProfileID: id))) != nil
    }

    public func save(_ password: String, forProfileID id: String) async throws {
        try await storage.setData(Data(password.utf8), for: Self.account(forProfileID: id))
    }

    /// Forgets the password. Not an error when none is stored.
    public func delete(forProfileID id: String) async throws {
        try await storage.deleteData(for: Self.account(forProfileID: id))
    }

    // MARK: Orphans (PLAN M10)

    /// The profiles whose saved password has lost its owner when the config changes from
    /// `before` to `after`: the ids that were there and are gone (deleted in the app, removed
    /// by "Replace everything", or deleted or renamed by hand in config.toml). Secret
    /// storage cannot be listed, so the change of the profile list is what the app goes by.
    /// In `before`'s order, without duplicates.
    public static func orphanedProfileIDs(before: [String], after: [String]) -> [String] {
        let kept = Set(after)
        var seen = Set<String>()
        return before.filter { !kept.contains($0) && seen.insert($0).inserted }
    }

    /// Forgets the saved passwords of `ids`. Best effort: a password that cannot be deleted
    /// now (the Keychain is locked) stays an orphan that nothing reads.
    public func deletePasswords(forProfileIDs ids: [String]) async {
        for id in ids { try? await delete(forProfileID: id) }
    }
}
