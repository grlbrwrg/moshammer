import Foundation
import Transport

/// One trusted host with its keys, for display.
public struct KnownHost: Sendable, Equatable, Identifiable {
    public var host: String
    public var port: Int
    public var keys: [SSHHostKey]
    /// `nil` for hosts trusted by a build that did not record the date.
    public var firstSeen: Date?

    public var id: String { "\(host):\(port)" }

    public init(host: String, port: Int, keys: [SSHHostKey], firstSeen: Date?) {
        self.host = host
        self.port = port
        self.keys = keys
        self.firstSeen = firstSeen
    }
}

/// A `KnownHostsStore` in one JSON file (the app keeps it in Application
/// Support). Host keys are public data, so the file needs no protection beyond
/// the app sandbox.
///
/// Host names are compared case-insensitively. The file is read on first use
/// and rewritten atomically on every change. A file that exists but cannot be
/// parsed is an error (and is left untouched): silently starting empty would
/// turn every known host back into "trust on first use".
public actor FileKnownHostsStore: KnownHostsStore {
    public enum StoreError: Error, Equatable, Sendable {
        case unreadable
        case corrupted
        case unwritable
    }

    struct Entry: Codable, Equatable {
        var host: String
        var port: Int
        var keys: [SSHHostKey]
        /// When the first key of this host was stored. Missing in files written before M2.
        var firstSeen: Date?
    }

    struct FileFormat: Codable {
        var version = 1
        var hosts: [Entry] = []
    }

    private let fileURL: URL
    private let now: @Sendable () -> Date
    private var entries: [Entry]?

    public init(fileURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.now = now
    }

    /// Every stored host, in the order they were first trusted (for the Known hosts screen).
    public func allHosts() async throws -> [KnownHost] {
        try load().map { KnownHost(host: $0.host, port: $0.port, keys: $0.keys, firstSeen: $0.firstSeen) }
    }

    public func knownKeys(host: String, port: Int) async throws -> [SSHHostKey] {
        let host = host.lowercased()
        return try load().first { $0.host == host && $0.port == port }?.keys ?? []
    }

    public func add(_ key: SSHHostKey, host: String, port: Int) async throws {
        let host = host.lowercased()
        var entries = try load()
        if let index = entries.firstIndex(where: { $0.host == host && $0.port == port }) {
            guard !entries[index].keys.contains(key) else { return }
            entries[index].keys.append(key)
        } else {
            entries.append(Entry(host: host, port: port, keys: [key], firstSeen: now()))
        }
        try save(entries)
    }

    public func removeAll(host: String, port: Int) async throws {
        let host = host.lowercased()
        var entries = try load()
        let before = entries.count
        entries.removeAll { $0.host == host && $0.port == port }
        if entries.count != before { try save(entries) }
    }

    // MARK: Backup (ADR 0017)

    /// The store as bytes, for the config backup in the Keychain, with the number of hosts.
    /// Host keys are public data. `nil` when nothing is stored.
    public func backupData() throws -> (data: Data, count: Int)? {
        let entries = try load()
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(FileFormat(hosts: entries)) else { return nil }
        return (data, entries.count)
    }

    /// Adds the hosts of a backup that this store does not know. A host that is already
    /// known keeps exactly the keys it has: a backup never replaces or extends them.
    /// - Returns: the number of hosts added.
    @discardableResult
    public func restoreBackup(_ data: Data) throws -> Int {
        guard let file = try? JSONDecoder().decode(FileFormat.self, from: data), file.version == 1 else {
            throw StoreError.corrupted
        }
        var entries = try load()
        var added = 0
        for entry in file.hosts {
            let host = entry.host.lowercased()
            guard !entry.keys.isEmpty, !entries.contains(where: { $0.host == host && $0.port == entry.port }) else {
                continue
            }
            entries.append(Entry(host: host, port: entry.port, keys: entry.keys, firstSeen: entry.firstSeen))
            added += 1
        }
        if added > 0 { try save(entries) }
        return added
    }

    private func load() throws -> [Entry] {
        if let entries { return entries }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            entries = []
            return []
        }
        guard let data = try? Data(contentsOf: fileURL) else { throw StoreError.unreadable }
        guard let file = try? JSONDecoder().decode(FileFormat.self, from: data), file.version == 1 else {
            throw StoreError.corrupted
        }
        entries = file.hosts
        return file.hosts
    }

    private func save(_ new: [Entry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(FileFormat(hosts: new)).write(to: fileURL, options: .atomic)
        } catch {
            throw StoreError.unwritable
        }
        entries = new
    }
}
