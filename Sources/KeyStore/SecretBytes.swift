import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Overwrites `bytes` with zeros in a way the optimiser may not elide (best effort).
func secureZero(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { secureZero($0) }
}

/// Overwrites the buffer with zeros in a way the optimiser may not elide (best effort).
func secureZero(_ buffer: UnsafeMutableRawBufferPointer) {
    guard let base = buffer.baseAddress, buffer.count > 0 else { return }
    #if canImport(Darwin)
    _ = memset_s(base, buffer.count, 0, buffer.count)
    #elseif canImport(Glibc) || canImport(Musl)
    explicit_bzero(base, buffer.count)
    #else
    let volatileBase = base.assumingMemoryBound(to: UInt8.self)
    for index in 0..<buffer.count { volatileBase[index] = 0 }
    #endif
}

/// Owned secret byte buffer (private key seed/scalar, Secure Enclave handle, …).
///
/// - `description`, `debugDescription` and the reflection mirror are redacted, so the bytes
///   cannot end up in logs through string interpolation, `print`, `dump` or a debugger summary.
/// - The backing storage is zeroed when the last copy goes away. This is best effort: Swift
///   values handed to or returned by other APIs (`Data`, crypto library key types) are copies
///   we cannot wipe.
public struct SecretBytes: Sendable {
    private final class Storage: @unchecked Sendable {
        // Never mutated after init except in deinit, so sharing across threads is safe.
        var bytes: [UInt8]
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        deinit { secureZero(&bytes) }
    }

    private let storage: Storage

    public init(_ bytes: [UInt8]) {
        storage = Storage(bytes)
    }

    public init<D: DataProtocol>(_ data: D) {
        storage = Storage(Array(data))
    }

    /// Takes ownership of `bytes` and wipes the caller's copy.
    init(consuming bytes: inout [UInt8]) {
        storage = Storage(bytes)
        secureZero(&bytes)
        bytes.removeAll()
    }

    public var count: Int { storage.bytes.count }
    public var isEmpty: Bool { storage.bytes.isEmpty }

    /// Gives temporary access to the secret bytes. Do not let the pointer escape.
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try storage.bytes.withUnsafeBytes(body)
    }

    /// Returns a `Data` copy, e.g. to hand to the Keychain. The copy is not wiped by us.
    public func copyData() -> Data { Data(storage.bytes) }

    /// Returns an array copy. Callers should `secureZero` it when done.
    func copyBytes() -> [UInt8] { storage.bytes }

    /// Constant-time comparison.
    public func constantTimeEquals(_ other: SecretBytes) -> Bool {
        let lhs = storage.bytes, rhs = other.storage.bytes
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in lhs.indices { diff |= lhs[index] ^ rhs[index] }
        return diff == 0
    }
}

extension SecretBytes: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "SecretBytes(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
