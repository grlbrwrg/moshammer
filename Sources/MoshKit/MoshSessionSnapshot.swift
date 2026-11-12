import Foundation

/// Everything needed to pick up a Mosh session from a new process while the server still runs
/// (see `docs/mosh.md`, "Resume").
///
/// **Secret.** The snapshot contains the session key. Store it in the Keychain only
/// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` or stricter), never in a file, in
/// `UserDefaults` or in a log. `description` and `debugDescription` redact the key.
///
/// A snapshot may be arbitrarily stale and may be used more than once: resuming never reuses a
/// (key, nonce) pair, see ``MoshSessionSnapshot/sequenceFloor``.
public struct MoshSessionSnapshot: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentVersion = 1

    /// Format version of this structure.
    public var version: Int
    /// The server's address as an IP literal (the address the session was established with).
    public var host: String
    /// The server's UDP port.
    public var port: Int
    /// The 16-byte AES-128 session key. **Secret.**
    public var key: Data
    /// A resumed session starts its datagram sequence numbers (the nonces) at or above this
    /// value. It lies 2^40 above the newest sequence number the session had used when the
    /// snapshot was taken, and the session refuses to ever reach it.
    public var sequenceFloor: UInt64
    /// The newest user input state the server had acknowledged.
    public var inputAckedState: UInt64
    /// The newest host output state the client had applied.
    public var hostState: UInt64
    /// The terminal size at the time of the snapshot.
    public var cols: Int
    public var rows: Int
    /// When the snapshot was taken (informational).
    public var createdAt: Date

    public init(
        version: Int = MoshSessionSnapshot.currentVersion,
        host: String,
        port: Int,
        key: Data,
        sequenceFloor: UInt64,
        inputAckedState: UInt64,
        hostState: UInt64,
        cols: Int,
        rows: Int,
        createdAt: Date
    ) {
        self.version = version
        self.host = host
        self.port = port
        self.key = key
        self.sequenceFloor = sequenceFloor
        self.inputAckedState = inputAckedState
        self.hostState = hostState
        self.cols = cols
        self.rows = rows
        self.createdAt = createdAt
    }

    public var description: String {
        "MoshSessionSnapshot(host: \(self.host), port: \(self.port), key: <redacted>, "
            + "sequenceFloor: \(self.sequenceFloor), inputAckedState: \(self.inputAckedState), "
            + "hostState: \(self.hostState), size: \(self.cols)x\(self.rows))"
    }

    public var debugDescription: String { self.description }
}

extension MoshSessionSnapshot: CustomReflectable {
    /// Keeps the key out of `dump()` and `String(reflecting:)` as well.
    public var customMirror: Mirror {
        Mirror(self, children: ["description": self.description], displayStyle: .struct)
    }
}
