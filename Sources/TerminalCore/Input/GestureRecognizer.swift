/// A point in the terminal view, in points (UIKit coordinates: y grows down).
public struct GesturePoint: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = GesturePoint(x: 0, y: 0)

    func distance(to other: GesturePoint) -> Double {
        ((x - other.x) * (x - other.x) + (y - other.y) * (y - other.y)).squareRoot()
    }

    var length: Double { distance(to: .zero) }
}

/// One update of a touch sequence, summarised by the UIKit glue.
public struct TouchSample: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case began
        case moved
        case ended
        /// The system took the touches away (incoming call, another
        /// recogniser): no tap or swipe is reported.
        case cancelled
    }

    public var phase: Phase
    /// Where the touches are (their centroid), in view points.
    public var location: GesturePoint
    /// Movement since `began`, in points; as `UIPanGestureRecognizer`
    /// reports it, so a second finger landing does not make it jump.
    public var translation: GesturePoint
    /// Fingers currently down (for `ended`: the fingers that were down).
    public var fingerCount: Int
    /// Seconds on a monotonic clock (`UITouch.timestamp`).
    public var timestamp: Double

    public init(_ phase: Phase, location: GesturePoint, translation: GesturePoint = .zero, fingerCount: Int = 1, timestamp: Double) {
        self.phase = phase
        self.location = location
        self.translation = translation
        self.fingerCount = fingerCount
        self.timestamp = timestamp
    }
}

/// A configurable gesture. Raw values match the keys of a config
/// `[[gesture_maps]]` entry (the config's `Gesture`).
public enum TerminalGesture: String, CaseIterable, Hashable, Sendable {
    case swipeLeft = "swipe_left"
    case swipeRight = "swipe_right"
    case twoFingerSwipeLeft = "two_finger_swipe_left"
    case twoFingerSwipeRight = "two_finger_swipe_right"
    case tap
    case doubleTap = "double_tap"
    case twoFingerTap = "two_finger_tap"
    case longPress = "long_press"
}

public enum SwipeDirection: Hashable, Sendable {
    /// The finger moved to the left.
    case left
    case right
}

/// What the recogniser decided.
public enum GestureEvent: Hashable, Sendable {
    case tap(GesturePoint)
    /// Reported at the first tap's location.
    case doubleTap(GesturePoint)
    case twoFingerTap(GesturePoint)
    case longPress(GesturePoint)
    case swipe(SwipeDirection, fingers: Int)
    /// The gesture locked to vertical. Feed the following `scrollChanged`
    /// deltas to `InputController.scrollChanged`; `location` is where it
    /// started (for the wheel event cell).
    case scrollBegan(location: GesturePoint, timestamp: Double)
    /// Vertical movement since the previous scroll event, points, positive =
    /// finger down. The first one carries the travel before the lock.
    case scrollChanged(deltaY: Double, timestamp: Double)
    case scrollEnded

    /// The configurable gesture this event triggers, if any.
    public var gesture: TerminalGesture? {
        switch self {
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .twoFingerTap: .twoFingerTap
        case .longPress: .longPress
        case .swipe(.left, let fingers): fingers == 2 ? .twoFingerSwipeLeft : .swipeLeft
        case .swipe(.right, let fingers): fingers == 2 ? .twoFingerSwipeRight : .swipeRight
        case .scrollBegan, .scrollChanged, .scrollEnded: nil
        }
    }
}

/// Every tunable number of the gesture recogniser, in one place. Distances in
/// points, times in seconds, angles in degrees from the horizontal axis.
public struct GestureThresholds: Hashable, Sendable {
    /// Movement within which a touch still counts as a tap or long press, and
    /// below which no direction is chosen. 10 pt (Apple's tap slop is
    /// similar; jitter of a resting finger stays well below it).
    public var movementSlop = 10.0
    /// Past the slop, a drag within this angle of the horizontal locks to a
    /// horizontal swipe. 30°.
    public var horizontalMaxAngle = 30.0
    /// Past the slop, a drag at least this steep locks to vertical scrolling.
    /// 50°.
    public var verticalMinAngle = 50.0
    /// A drag between the two angles stays undecided until it is this long,
    /// then locks to its dominant axis (|dy| ≥ |dx| → vertical). 30 pt.
    public var forcedLockDistance = 30.0
    /// A horizontal drag of at least this much is a swipe. 60 pt.
    public var swipeMinDistance = 60.0
    /// A shorter horizontal drag is a swipe if it is at least this long… 30 pt
    public var flickMinDistance = 30.0
    /// …and its speed at release, in the swipe's direction, is at least this
    /// (points per second). 500 pt/s.
    public var flickMinVelocity = 500.0
    /// Release speed is measured over this trailing window. 0.1 s.
    public var velocityWindow = 0.1
    /// A second tap must begin within this time after the first ended. 0.35 s.
    public var doubleTapInterval = 0.35
    /// …and within this distance of it. 40 pt.
    public var doubleTapSlop = 40.0
    /// One finger held within the slop this long is a long press. 0.5 s
    /// (`UILongPressGestureRecognizer`'s default).
    public var longPressDuration = 0.5

    public init() {}
}

/// Platform-independent gesture classification for the terminal view.
///
/// Feed every `TouchSample` to `handle(_:)`, and call `advance(to:)` when
/// `nextDeadline` passes (a timer in the UIKit glue): single taps wait for a
/// possible double tap, and long presses fire while the finger is still down.
///
/// Rules:
/// - **Direction lock:** nothing is decided until the translation leaves the
///   `movementSlop`. Then the angle picks vertical (scroll) or horizontal
///   (swipe); in between, the gesture waits until `forcedLockDistance` and
///   takes the dominant axis. The lock uses the total translation since
///   `began`, so jitter cancels out, and it never changes within a gesture.
/// - **Scroll:** vertical lock with any number of fingers. Horizontal motion
///   is ignored from then on.
/// - **Swipe:** horizontal lock, reported at release (so it can be aborted by
///   moving back), with 1 or 2 fingers (the most fingers seen during the
///   gesture). The final horizontal translation must reach
///   `swipeMinDistance`, or `flickMinDistance` with `flickMinVelocity` in the
///   same direction. Three or more fingers report nothing.
/// - **Tap:** released within the slop before the long-press time. With
///   double taps enabled, a single tap is reported after `doubleTapInterval`
///   unless a second tap begins in time and close by; with them disabled it
///   is reported at release. A second touch that turns into anything else
///   reports the pending tap first.
/// - **Two-finger tap:** released within the slop, two fingers at most.
/// - **Long press:** one finger within the slop for `longPressDuration`.
///   The rest of that gesture is ignored.
/// - **Cancelled** touches report only `scrollEnded` if scrolling.
public struct GestureRecognizer: Sendable {
    public enum DirectionLock: Hashable, Sendable {
        case undecided
        case vertical
        case horizontal
    }

    public var thresholds: GestureThresholds
    /// Whether a double tap has an action. When false, taps are reported at
    /// release without waiting.
    public var doubleTapEnabled: Bool

    private struct Active {
        var start: GesturePoint
        var startTime: Double
        var maxFingers: Int
        var lock = DirectionLock.undecided
        var translation = GesturePoint.zero
        var longPressed = false
        /// Began soon after, and close to, a pending tap.
        var doubleTapCandidate = false
        var lastScrollY = 0.0
        /// (time, x translation) samples for the release velocity.
        var recent: [(time: Double, x: Double)] = []
    }

    private struct PendingTap {
        var location: GesturePoint
        var endTime: Double
    }

    private var active: Active?
    private var pendingTap: PendingTap?

    public init(thresholds: GestureThresholds = GestureThresholds(), doubleTapEnabled: Bool = true) {
        self.thresholds = thresholds
        self.doubleTapEnabled = doubleTapEnabled
    }

    /// The direction lock of the gesture in progress, if any.
    public var currentLock: DirectionLock? { active?.lock }

    /// When `advance(to:)` should be called next, or `nil` if nothing is
    /// waiting on time.
    public var nextDeadline: Double? {
        var deadlines: [Double] = []
        if let pendingTap, active?.doubleTapCandidate != true {
            deadlines.append(pendingTap.endTime + thresholds.doubleTapInterval)
        }
        if let active, isLongPressEligible(active) {
            deadlines.append(active.startTime + thresholds.longPressDuration)
        }
        return deadlines.min()
    }

    /// Fires what is due at `time`: a pending single tap, or a long press.
    public mutating func advance(to time: Double) -> [GestureEvent] {
        var events: [GestureEvent] = []
        if let pendingTap, active?.doubleTapCandidate != true,
           time >= pendingTap.endTime + thresholds.doubleTapInterval {
            events.append(.tap(pendingTap.location))
            self.pendingTap = nil
        }
        fireLongPressIfDue(at: time, into: &events)
        return events
    }

    public mutating func handle(_ sample: TouchSample) -> [GestureEvent] {
        var events: [GestureEvent] = []
        switch sample.phase {
        case .began: began(sample, into: &events)
        case .moved: moved(sample, into: &events)
        case .ended: ended(sample, into: &events)
        case .cancelled: cancelled(into: &events)
        }
        return events
    }

    // MARK: Phases

    private mutating func began(_ sample: TouchSample, into events: inout [GestureEvent]) {
        if active != nil { cancelled(into: &events) }
        var gesture = Active(start: sample.location, startTime: sample.timestamp, maxFingers: max(1, sample.fingerCount))
        if let pendingTap {
            let inTime = sample.timestamp - pendingTap.endTime <= thresholds.doubleTapInterval
            let close = sample.location.distance(to: pendingTap.location) <= thresholds.doubleTapSlop
            if inTime, close, sample.fingerCount <= 1 {
                gesture.doubleTapCandidate = true
            } else {
                events.append(.tap(pendingTap.location))
                self.pendingTap = nil
            }
        }
        gesture.recent = [(sample.timestamp, 0)]
        active = gesture
    }

    private mutating func moved(_ sample: TouchSample, into events: inout [GestureEvent]) {
        fireLongPressIfDue(at: sample.timestamp, into: &events)
        guard var gesture = active, !gesture.longPressed else { return }
        update(&gesture, with: sample)

        if gesture.lock == .undecided, let lock = decideLock(gesture.translation) {
            gesture.lock = lock
            flushCandidate(&gesture, into: &events)
            if lock == .vertical {
                events.append(.scrollBegan(location: gesture.start, timestamp: sample.timestamp))
            }
        }
        if gesture.lock == .vertical {
            let delta = gesture.translation.y - gesture.lastScrollY
            gesture.lastScrollY = gesture.translation.y
            if delta != 0 { events.append(.scrollChanged(deltaY: delta, timestamp: sample.timestamp)) }
        }
        active = gesture
    }

    private mutating func ended(_ sample: TouchSample, into events: inout [GestureEvent]) {
        fireLongPressIfDue(at: sample.timestamp, into: &events)
        guard var gesture = active else { return }
        active = nil
        if gesture.longPressed { return }
        update(&gesture, with: sample)

        switch gesture.lock {
        case .vertical:
            let delta = gesture.translation.y - gesture.lastScrollY
            if delta != 0 { events.append(.scrollChanged(deltaY: delta, timestamp: sample.timestamp)) }
            events.append(.scrollEnded)
        case .horizontal:
            if let swipe = classifySwipe(gesture) { events.append(swipe) }
        case .undecided:
            guard gesture.translation.length < thresholds.movementSlop else {
                // An ambiguous drag that never locked: nothing.
                flushCandidate(&gesture, into: &events)
                return
            }
            switch gesture.maxFingers {
            case 1:
                if gesture.doubleTapCandidate, let pendingTap {
                    events.append(.doubleTap(pendingTap.location))
                    self.pendingTap = nil
                } else if doubleTapEnabled {
                    pendingTap = PendingTap(location: gesture.start, endTime: sample.timestamp)
                } else {
                    events.append(.tap(gesture.start))
                }
            case 2:
                flushCandidate(&gesture, into: &events)
                events.append(.twoFingerTap(gesture.start))
            default:
                flushCandidate(&gesture, into: &events)
            }
        }
    }

    private mutating func cancelled(into events: inout [GestureEvent]) {
        guard let gesture = active else { return }
        active = nil
        if gesture.lock == .vertical, !gesture.longPressed { events.append(.scrollEnded) }
        // A pending first tap stays pending and fires at its deadline.
    }

    // MARK: Helpers

    private func update(_ gesture: inout Active, with sample: TouchSample) {
        gesture.translation = sample.translation
        gesture.maxFingers = max(gesture.maxFingers, sample.fingerCount)
        gesture.recent.append((sample.timestamp, sample.translation.x))
        let cutoff = sample.timestamp - thresholds.velocityWindow
        // Keep one sample at or before the window start as the anchor.
        while gesture.recent.count > 2, gesture.recent[1].time <= cutoff { gesture.recent.removeFirst() }
    }

    private func decideLock(_ translation: GesturePoint) -> DirectionLock? {
        let distance = translation.length
        guard distance >= thresholds.movementSlop else { return nil }
        // angle ≤ θ  ⇔  |dy| ≤ |dx|·tan θ
        let dx = abs(translation.x), dy = abs(translation.y)
        if dy <= dx * tanDegrees(thresholds.horizontalMaxAngle) { return .horizontal }
        if dy >= dx * tanDegrees(thresholds.verticalMinAngle) { return .vertical }
        guard distance >= thresholds.forcedLockDistance else { return nil }
        return abs(translation.y) >= abs(translation.x) ? .vertical : .horizontal
    }

    private func classifySwipe(_ gesture: Active) -> GestureEvent? {
        guard (1...2).contains(gesture.maxFingers) else { return nil }
        let dx = gesture.translation.x
        guard dx != 0 else { return nil }
        var isSwipe = abs(dx) >= thresholds.swipeMinDistance
        if !isSwipe, abs(dx) >= thresholds.flickMinDistance,
           let first = gesture.recent.first, let last = gesture.recent.last, last.time > first.time {
            let velocity = (last.x - first.x) / (last.time - first.time)
            // Only speed in the direction of the swipe counts.
            isSwipe = velocity * (dx < 0 ? -1 : 1) >= thresholds.flickMinVelocity
        }
        guard isSwipe else { return nil }
        return .swipe(dx < 0 ? .left : .right, fingers: gesture.maxFingers)
    }

    private func isLongPressEligible(_ gesture: Active) -> Bool {
        !gesture.longPressed && gesture.lock == .undecided && gesture.maxFingers == 1
            && gesture.translation.length < thresholds.movementSlop
    }

    private mutating func fireLongPressIfDue(at time: Double, into events: inout [GestureEvent]) {
        guard var gesture = active, isLongPressEligible(gesture),
              time >= gesture.startTime + thresholds.longPressDuration else { return }
        flushCandidate(&gesture, into: &events)
        gesture.longPressed = true
        events.append(.longPress(gesture.start))
        active = gesture
    }

    /// The touch in progress will not be a double tap: report the pending
    /// first tap now, before whatever this touch becomes.
    private mutating func flushCandidate(_ gesture: inout Active, into events: inout [GestureEvent]) {
        guard gesture.doubleTapCandidate else { return }
        gesture.doubleTapCandidate = false
        if let pendingTap {
            events.append(.tap(pendingTap.location))
            self.pendingTap = nil
        }
    }
}

/// tan of an angle in degrees, for comparing drag slopes against the
/// threshold angles without Foundation. Clamped to [0°, 89.9°].
func tanDegrees(_ degrees: Double) -> Double {
    let radians = min(max(degrees, 0), 89.9) * .pi / 180
    return sinApprox(radians) / cosApprox(radians)
}

private func sinApprox(_ x: Double) -> Double {
    // Taylor series, accurate on [0, π/2].
    var term = x, sum = x
    for n in 1...10 {
        term *= -x * x / Double((2 * n) * (2 * n + 1))
        sum += term
    }
    return sum
}

private func cosApprox(_ x: Double) -> Double {
    var term = 1.0, sum = 1.0
    for n in 1...10 {
        term *= -x * x / Double((2 * n - 1) * (2 * n))
        sum += term
    }
    return sum
}
