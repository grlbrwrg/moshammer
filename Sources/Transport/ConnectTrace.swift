import Synchronization

/// When the steps of bringing sessions back happened, for finding out where a slow start
/// spends its time. Names and milliseconds only: no hosts, no keys, no terminal content.
/// Kept in memory, shown in Settings ("Copy start timings"), never sent anywhere.
///
/// One trace for the process: marks of several sessions interleave, in the order they
/// happened.
public final class ConnectTrace: Sendable {
    public static let shared = ConnectTrace()

    private struct State {
        var origin: ContinuousClock.Instant?
        var marks: [(name: String, at: Duration)] = []
        var counts: [String: Int] = [:]
    }

    /// Marks kept in all, and per name (a retry loop must not push out the rest).
    static let limit = 80
    static let limitPerName = 12

    private let state = Mutex(State())
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// Notes that `name` happened now. The first mark is time 0.
    public func mark(_ name: String) {
        let time = now()
        state.withLock { state in
            let origin = state.origin ?? time
            state.origin = origin
            let count = state.counts[name, default: 0]
            state.counts[name] = count + 1
            guard count < Self.limitPerName, state.marks.count < Self.limit else { return }
            state.marks.append((name, time - origin))
        }
    }

    /// One mark per line: milliseconds since the first one, then the name. Names that
    /// occurred more often than they are listed end with their count.
    public var report: String {
        state.withLock { state in
            var lines = state.marks.map { mark -> String in
                let ms = mark.at.components.seconds * 1000 + mark.at.components.attoseconds / 1_000_000_000_000_000
                return "\(ms) \(mark.name)"
            }
            for (name, count) in state.counts.sorted(by: { $0.key < $1.key }) where count > Self.limitPerName {
                lines.append("(\(name) ×\(count))")
            }
            return lines.joined(separator: "\n")
        }
    }
}
