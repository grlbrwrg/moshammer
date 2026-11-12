import Synchronization

/// Byte counters of one session, for the debug HUD. Totals only; the HUD
/// derives rates from two snapshots.
public final class ThroughputCounters: Sendable {
    public struct Snapshot: Equatable, Sendable {
        /// Bytes received from the transport and fed to the engine.
        public var bytesReceived: UInt64 = 0
        /// Chunks received from the transport.
        public var chunksReceived: UInt64 = 0
        /// Bytes written to the transport (input and terminal replies).
        public var bytesSent: UInt64 = 0

        public init() {}
    }

    private let storage = Mutex(Snapshot())

    public init() {}

    public var snapshot: Snapshot { storage.withLock { $0 } }

    func addReceived(_ count: Int) {
        storage.withLock {
            $0.bytesReceived &+= UInt64(count)
            $0.chunksReceived &+= 1
        }
    }

    func addSent(_ count: Int) {
        storage.withLock { $0.bytesSent &+= UInt64(count) }
    }
}

/// Lets a paused display link be woken by the feed thread without a main-queue
/// hop per chunk of output.
///
/// The drawing side calls `arm()` when it goes idle (and then checks once more
/// for pending changes, to close the race with output that arrived just
/// before). The feed side calls `fire()` after each chunk; it returns `true`
/// only for the first chunk after an `arm()`, and only then is the wake-up
/// dispatched.
public final class WakeLatch: Sendable {
    private let armed = Mutex(false)

    public init() {}

    public func arm() {
        armed.withLock { $0 = true }
    }

    public func disarm() {
        armed.withLock { $0 = false }
    }

    /// Disarms the latch. `true` if it was armed.
    public func fire() -> Bool {
        armed.withLock { value in
            let was = value
            value = false
            return was
        }
    }
}
