import Foundation

/// What happened on a walk, for finding out why something was not heard or not sent
/// (ADR 0024).
///
/// Kept in memory only, for the walk and until the next one starts; it leaves the app
/// when the user copies it. It holds what the recogniser heard, because that is what is
/// being looked for; of what the agents say it holds the length only.
public struct WalkingLog: Sendable {
    /// The oldest lines are dropped beyond this.
    public static let maxLines = 1500

    public private(set) var lines: [String] = []
    private var start: Double?
    private var dropped = 0

    public init() {}

    public var isEmpty: Bool { self.lines.isEmpty }

    /// - Parameter time: a monotonic clock in seconds; lines are stamped relative to the
    ///   first one.
    public mutating func add(_ text: String, time: Double) {
        let start = self.start ?? time
        self.start = start
        let elapsed = max(0, time - start)
        let stamp = String(format: "%7.2f", elapsed)
        self.lines.append("\(stamp)  \(text)")
        if self.lines.count > Self.maxLines {
            self.dropped += self.lines.count - Self.maxLines
            self.lines.removeFirst(self.lines.count - Self.maxLines)
        }
    }

    public var text: String {
        var out = self.lines
        if self.dropped > 0 { out.insert("(\(self.dropped) older lines dropped)", at: 0) }
        return out.joined(separator: "\n")
    }
}
