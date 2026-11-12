/// Tells a two-finger pinch (zoom the text) from two-finger scrolling, swiping and tapping.
///
/// Pure, like `GestureRecognizer`: the view passes every touch change and gets back at most
/// one event. The two recognisers see the same touches until a pinch begins; from then on the
/// view feeds only this one, until every finger has lifted.
///
/// ## The rule
/// With exactly two fingers down, compare how much the distance between them changed
/// (*spread*) with how far their midpoint travelled (*travel*), both since the second finger
/// landed:
/// - spread ≥ `beginSpread` and spread ≥ `dominance` × travel → a pinch begins;
/// - travel ≥ `rejectTravel` first → the fingers are scrolling or swiping together, and the
///   sequence can no longer become a pinch (a long two-finger scroll never turns into a zoom
///   half-way);
/// - a third finger ends any chance of a pinch as well.
/// Fingers that scroll in parallel keep their distance, and fingers that pinch keep their
/// midpoint, so the two cases separate early and cleanly.
public struct PinchRecognizer: Sendable {
    public struct Thresholds: Hashable, Sendable {
        /// Points the finger distance must change before a pinch begins.
        public var beginSpread = 24.0
        /// The spread must be at least this many times the midpoint's travel.
        public var dominance = 1.5
        /// Midpoint travel (points) after which the sequence is a scroll or swipe for good.
        public var rejectTravel = 30.0
        /// Fingers closer than this are not measured (the ratio would explode).
        public var minimumDistance = 20.0

        public init() {}
    }

    public enum Event: Hashable, Sendable {
        /// A pinch was recognised. The scale is 1 here: zooming starts from this moment, so
        /// the text does not jump by the spread it took to recognise the pinch.
        case began
        /// The finger distance relative to the distance at `began`.
        case changed(scale: Double)
        /// A finger lifted (or the touches were cancelled): the pinch is over.
        case ended
    }

    private enum State: Hashable, Sendable {
        /// Fewer than two fingers so far.
        case idle
        /// Two fingers down, undecided.
        case tracking(startDistance: Double, startMidpoint: GesturePoint)
        case pinching(referenceDistance: Double)
        /// Not a pinch, or a finished one: nothing more until all fingers are up.
        case done
    }

    public var thresholds: Thresholds
    private var state = State.idle
    private var points: [Int: GesturePoint] = [:]

    public init(thresholds: Thresholds = Thresholds()) {
        self.thresholds = thresholds
    }

    /// A pinch is in progress.
    public var isPinching: Bool {
        if case .pinching = state { return true }
        return false
    }

    /// The touch sequence belongs to the pinch: it is in progress, or it ended and fingers are
    /// still down. The view keeps these touches away from the other recogniser.
    public private(set) var ownsSequence = false

    public mutating func began(_ touches: [(id: Int, location: GesturePoint)]) -> Event? {
        for touch in touches { points[touch.id] = touch.location }
        return evaluate()
    }

    public mutating func moved(_ touches: [(id: Int, location: GesturePoint)]) -> Event? {
        for touch in touches where points[touch.id] != nil { points[touch.id] = touch.location }
        return evaluate()
    }

    public mutating func ended(_ ids: [Int]) -> Event? {
        for id in ids { points[id] = nil }
        let event = evaluate()
        if points.isEmpty {
            state = .idle
            ownsSequence = false
        }
        return event
    }

    /// The system took the touches away.
    public mutating func cancelled() -> Event? {
        let wasPinching = isPinching
        points = [:]
        state = .idle
        ownsSequence = false
        return wasPinching ? .ended : nil
    }

    private mutating func evaluate() -> Event? {
        let fingers = points.count
        switch state {
        case .idle:
            if fingers == 2, let (distance, midpoint) = measure(), distance >= thresholds.minimumDistance {
                state = .tracking(startDistance: distance, startMidpoint: midpoint)
            } else if fingers >= 2 {
                state = .done
            }
            return nil

        case .tracking(let startDistance, let startMidpoint):
            guard fingers == 2, let (distance, midpoint) = measure() else {
                // A finger lifted (a tap or the end of a swipe) or a third one landed.
                state = fingers == 0 ? .idle : .done
                return nil
            }
            let spread = abs(distance - startDistance)
            let dx = midpoint.x - startMidpoint.x
            let dy = midpoint.y - startMidpoint.y
            let travel = (dx * dx + dy * dy).squareRoot()
            if spread >= thresholds.beginSpread, spread >= thresholds.dominance * travel,
               distance >= thresholds.minimumDistance {
                state = .pinching(referenceDistance: distance)
                ownsSequence = true
                return .began
            }
            if travel >= thresholds.rejectTravel { state = .done }
            return nil

        case .pinching(let reference):
            guard fingers == 2, let (distance, _) = measure() else {
                state = .done
                return .ended
            }
            return .changed(scale: max(distance, 1) / reference)

        case .done:
            return nil
        }
    }

    /// Distance and midpoint of the two fingers.
    private func measure() -> (distance: Double, midpoint: GesturePoint)? {
        guard points.count == 2 else { return nil }
        let pair = Array(points.values)
        let dx = pair[0].x - pair[1].x
        let dy = pair[0].y - pair[1].y
        return ((dx * dx + dy * dy).squareRoot(), GesturePoint(x: (pair[0].x + pair[1].x) / 2, y: (pair[0].y + pair[1].y) / 2))
    }
}
