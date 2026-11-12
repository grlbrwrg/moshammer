import TerminalCore

/// Summarises raw touches (any number of fingers) into the `TouchSample`s that
/// `GestureRecognizer` consumes. Pure: the UIKit glue passes touch identities, points and
/// timestamps.
///
/// - One touch sequence runs from the first finger down to the last finger up: `began`, any
///   number of `moved`, then `ended` (or `cancelled`). More fingers landing or lifting in
///   between are `moved` samples with a new finger count.
/// - `translation` accumulates the average movement of the fingers that are down, so a finger
///   landing or lifting never makes it jump (as `UIPanGestureRecognizer` does).
/// - `verticalVelocity` is measured over a short trailing window, for scroll momentum.
public struct TouchTracker: Sendable {
    public struct Touch: Hashable, Sendable {
        public var id: Int
        public var location: GesturePoint

        public init(id: Int, location: GesturePoint) {
            self.id = id
            self.location = location
        }
    }

    /// Seconds of history used for `verticalVelocity`.
    public var velocityWindow = 0.1

    private var points: [Int: GesturePoint] = [:]
    private var translation = GesturePoint.zero
    private var recent: [(time: Double, y: Double)] = []

    public init() {}

    public var isTracking: Bool { !points.isEmpty }
    public var fingerCount: Int { points.count }

    /// Fingers touched down.
    public mutating func began(_ touches: [Touch], at time: Double) -> TouchSample? {
        guard !touches.isEmpty else { return nil }
        let first = points.isEmpty
        if first {
            translation = .zero
            recent = [(time, 0)]
        }
        for touch in touches { points[touch.id] = touch.location }
        return sample(first ? .began : .moved, at: time)
    }

    /// Fingers moved. Unknown ids (touches of a cancelled sequence) are ignored.
    public mutating func moved(_ touches: [Touch], at time: Double) -> TouchSample? {
        guard apply(touches) else { return nil }
        record(time)
        return sample(.moved, at: time)
    }

    /// Fingers lifted, at these final locations. `ended` when it was the last one.
    public mutating func ended(_ touches: [Touch], at time: Double) -> TouchSample? {
        let known = touches.filter { points[$0.id] != nil }
        guard !known.isEmpty else { return nil }
        _ = apply(known)
        record(time)
        let before = points.count
        let location = centroid
        for touch in known { points[touch.id] = nil }
        if points.isEmpty {
            return TouchSample(.ended, location: location, translation: translation, fingerCount: before, timestamp: time)
        }
        return sample(.moved, at: time)
    }

    /// The system took the touches away. The whole sequence is over; fingers still on the
    /// glass are ignored until they lift.
    public mutating func cancelled(at time: Double) -> TouchSample? {
        guard !points.isEmpty else { return nil }
        let result = TouchSample(
            .cancelled, location: centroid, translation: translation, fingerCount: points.count, timestamp: time)
        points = [:]
        recent = []
        return result
    }

    /// Vertical speed (points per second, positive = down) over the trailing window ending at
    /// the last sample. 0 when the fingers rested for the whole window before `time`.
    public func verticalVelocity(at time: Double) -> Double {
        guard let last = recent.last, let first = recent.first, last.time > first.time else { return 0 }
        // A finger that stopped before lifting has no velocity, however fast it was before.
        guard time - last.time <= velocityWindow else { return 0 }
        return (last.y - first.y) / (last.time - first.time)
    }

    // MARK: Helpers

    private var centroid: GesturePoint {
        guard !points.isEmpty else { return .zero }
        let count = Double(points.count)
        return GesturePoint(
            x: points.values.reduce(0) { $0 + $1.x } / count, y: points.values.reduce(0) { $0 + $1.y } / count)
    }

    /// Moves known touches and adds their average movement to the translation.
    private mutating func apply(_ touches: [Touch]) -> Bool {
        var dx = 0.0, dy = 0.0
        var any = false
        for touch in touches {
            guard let old = points[touch.id] else { continue }
            dx += touch.location.x - old.x
            dy += touch.location.y - old.y
            points[touch.id] = touch.location
            any = true
        }
        guard any else { return false }
        let count = Double(points.count)
        translation.x += dx / count
        translation.y += dy / count
        return true
    }

    private mutating func record(_ time: Double) {
        recent.append((time, translation.y))
        let cutoff = time - velocityWindow
        // Keep one sample at or before the window start as the anchor.
        while recent.count > 2, recent[1].time <= cutoff { recent.removeFirst() }
    }

    private func sample(_ phase: TouchSample.Phase, at time: Double) -> TouchSample {
        TouchSample(phase, location: centroid, translation: translation, fingerCount: points.count, timestamp: time)
    }
}
