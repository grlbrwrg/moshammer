import Foundation
import KeyStore
import MoshKit

/// The Mosh sessions that can be resumed after the app was ended: one
/// `MoshSessionSnapshot` per live session, in secret storage (the app: the Keychain,
/// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never synchronized; tests: in memory).
///
/// A snapshot holds the session key, so it is only ever handed to `MoshTransport` and never
/// logged or written to a file. `sessions.json` refers to a snapshot by its key (a random
/// id per session), nothing more.
///
/// ## One user per snapshot
/// AES-OCB breaks when two processes or transports send with the same key and nonce
/// (`docs/mosh.md`, "Nonce safety"), and two clients of one server session would fight over
/// it. So a snapshot belongs to at most one transport at a time, through a `Lease`:
/// - `claim` hands out the stored snapshot for a resume and refuses while a lease on the
///   key is active;
/// - `takeOver` gives a new session (after a bootstrap) the key and invalidates older
///   leases, so a transport that is still shutting down can neither overwrite nor delete
///   the new session's snapshot;
/// - `save` and `release` do nothing for a lease that is no longer the current one.
///
/// Storage operations run one after the other, in the order they were asked for.
public actor MoshSnapshotStore {
    /// The Keychain service of the app's snapshot items.
    public static let keychainService = "com.grlbrwrg.moshammer.mosh-sessions"
    static let accountPrefix = "mosh-session."
    static let indexAccount = "mosh-sessions.index"

    public struct Lease: Equatable, Sendable {
        public let key: String
        let serial: UInt64
    }

    private let storage: any SecretStorage
    private var owners: [String: UInt64] = [:]
    private var nextSerial: UInt64 = 1
    private var tail: Task<Void, Never>?
    /// The keys with a stored snapshot, as far as this process knows; `nil` until read.
    private var index: Set<String>?

    public init(storage: any SecretStorage) {
        self.storage = storage
    }

    public static func account(for key: String) -> String { accountPrefix + key }

    // MARK: Leases

    /// The stored snapshot of `key`, for a resume. `nil` when there is none, when it is
    /// unreadable (then it is removed), or when another transport holds the key.
    public func claim(_ key: String) async -> (snapshot: MoshSessionSnapshot, lease: Lease)? {
        guard owners[key] == nil else { return nil }
        // Reserve before the first suspension point: a second claim must not get in.
        let lease = makeLease(key)
        let snapshot: MoshSessionSnapshot? = await serialized { [storage] in
            guard let data = try? await storage.data(for: Self.account(for: key)) else { return nil }
            return try? JSONDecoder().decode(MoshSessionSnapshot.self, from: data)
        }
        guard isCurrent(lease) else { return nil }
        guard let snapshot, snapshot.version == MoshSessionSnapshot.currentVersion else {
            await release(lease, delete: true)
            return nil
        }
        return (snapshot, lease)
    }

    /// The key now belongs to a new session; older leases on it are void.
    public func takeOver(_ key: String) -> Lease {
        makeLease(key)
    }

    public func isCurrent(_ lease: Lease) -> Bool {
        owners[lease.key] == lease.serial
    }

    /// Stores the session's newest snapshot. Returns whether it was written.
    @discardableResult
    public func save(_ snapshot: MoshSessionSnapshot, for lease: Lease) async -> Bool {
        guard isCurrent(lease), let data = try? JSONEncoder().encode(snapshot) else { return false }
        return await serialized { [storage] in
            // Checked again when its turn comes: the key may have changed hands meanwhile.
            guard await self.isCurrent(lease) else { return false }
            do {
                try await storage.setData(data, for: Self.account(for: lease.key))
            } catch {
                // The device is locked or the Keychain refused: the previous snapshot stays,
                // and a stale snapshot is still a valid one.
                return false
            }
            await self.noteStored(lease.key, present: true)
            return true
        }
    }

    /// The transport is done with the key. `delete` when the remote session is over (closed,
    /// ended, gone): nothing is left to resume.
    public func release(_ lease: Lease, delete: Bool) async {
        guard isCurrent(lease) else { return }
        guard delete else {
            owners[lease.key] = nil
            return
        }
        await serialized { [storage] in
            guard await self.isCurrent(lease) else { return }
            try? await storage.deleteData(for: Self.account(for: lease.key))
            await self.noteStored(lease.key, present: false)
            await self.dropOwner(lease)
        }
    }

    /// Removes the snapshot of a key nobody holds (a session that was closed while it had no
    /// connection). Does nothing while a transport holds the key: that one cleans up itself.
    public func discard(_ key: String) async {
        guard owners[key] == nil else { return }
        await serialized { [storage] in
            guard await self.owner(of: key) == nil else { return }
            try? await storage.deleteData(for: Self.account(for: key))
            await self.noteStored(key, present: false)
        }
    }

    /// Removes the snapshots of sessions that no longer exist (the app was ended between
    /// closing a session and forgetting its snapshot). Keys that are held stay.
    public func prune(keeping keys: Set<String>) async {
        let known = await loadIndex()
        for key in known.subtracting(keys) { await discard(key) }
    }

    /// Whether a snapshot is stored for `key` (for tests and diagnostics; no secret).
    public func hasSnapshot(_ key: String) async -> Bool {
        await serialized { [storage] in
            ((try? await storage.data(for: Self.account(for: key))) ?? nil) != nil
        }
    }

    /// The stored snapshot without taking the key (tests only: a snapshot that is read
    /// must otherwise belong to exactly one transport).
    func peek(_ key: String) async -> MoshSessionSnapshot? {
        await serialized { [storage] in
            guard let data = try? await storage.data(for: Self.account(for: key)) else { return nil }
            return try? JSONDecoder().decode(MoshSessionSnapshot.self, from: data)
        }
    }

    // MARK: Internals

    private func makeLease(_ key: String) -> Lease {
        let lease = Lease(key: key, serial: nextSerial)
        nextSerial += 1
        owners[key] = lease.serial
        return lease
    }

    private func owner(of key: String) -> UInt64? { owners[key] }

    private func dropOwner(_ lease: Lease) {
        if owners[lease.key] == lease.serial { owners[lease.key] = nil }
    }

    /// Runs `operation` after every operation queued before it.
    private func serialized<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T {
        let previous = tail
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func loadIndex() async -> Set<String> {
        if let index { return index }
        let stored: Set<String> = await serialized { [storage] in
            guard let data = try? await storage.data(for: Self.indexAccount),
                let keys = try? JSONDecoder().decode([String].self, from: data)
            else { return [] }
            return Set(keys)
        }
        // Operations that ran meanwhile may have added keys.
        let merged = stored.union(index ?? [])
        index = merged
        return merged
    }

    /// Called from inside a serialized operation: keeps the list of stored keys, which is
    /// what `prune` goes by (secret storage cannot be listed).
    private func noteStored(_ key: String, present: Bool) async {
        var keys: Set<String>
        if let index {
            keys = index
        } else {
            let stored = try? await readIndex()
            keys = Set(stored ?? [])
        }
        guard keys.contains(key) != present else {
            index = keys
            return
        }
        if present { keys.insert(key) } else { keys.remove(key) }
        index = keys
        if let data = try? JSONEncoder().encode(keys.sorted()) {
            try? await storage.setData(data, for: Self.indexAccount)
        }
    }

    private func readIndex() async throws -> [String] {
        guard let data = try await storage.data(for: Self.indexAccount) else { return [] }
        return try JSONDecoder().decode([String].self, from: data)
    }
}
