import TerminalCore
import Testing

/// Builds touch scripts: `p(x, y)` points, `s(…)` samples.
private func p(_ x: Double, _ y: Double) -> GesturePoint { GesturePoint(x: x, y: y) }

private let origin = p(100, 200)

private func began(_ t: Double, at location: GesturePoint = origin, fingers: Int = 1) -> TouchSample {
    TouchSample(.began, location: location, fingerCount: fingers, timestamp: t)
}

private func moved(_ t: Double, _ dx: Double, _ dy: Double, fingers: Int = 1) -> TouchSample {
    TouchSample(.moved, location: p(origin.x + dx, origin.y + dy), translation: p(dx, dy), fingerCount: fingers, timestamp: t)
}

private func ended(_ t: Double, _ dx: Double = 0, _ dy: Double = 0, fingers: Int = 1) -> TouchSample {
    TouchSample(.ended, location: p(origin.x + dx, origin.y + dy), translation: p(dx, dy), fingerCount: fingers, timestamp: t)
}

private func run(_ recognizer: inout GestureRecognizer, _ samples: [TouchSample]) -> [GestureEvent] {
    samples.flatMap { recognizer.handle($0) }
}

private func run(_ samples: [TouchSample], doubleTap: Bool = false) -> [GestureEvent] {
    var r = GestureRecognizer(doubleTapEnabled: doubleTap)
    return run(&r, samples)
}

/// Only the non-scroll-delta events, for classification tables.
private func kinds(_ events: [GestureEvent]) -> [String] {
    events.compactMap { event in
        switch event {
        case .tap: "tap"
        case .doubleTap: "doubleTap"
        case .twoFingerTap: "twoFingerTap"
        case .longPress: "longPress"
        case .swipe(let d, let f): "swipe(\(d),\(f))"
        case .scrollBegan: "scrollBegan"
        case .scrollChanged: nil
        case .scrollEnded: "scrollEnded"
        }
    }
}

private func scrollTotal(_ events: [GestureEvent]) -> Double {
    events.reduce(0) { sum, e in
        if case .scrollChanged(let dy, _) = e { return sum + dy }
        return sum
    }
}

@Suite struct GestureClassificationTests {
    /// (name, samples, expected kinds). Double taps disabled: taps report at release.
    static let table: [(String, [TouchSample], [String])] = [
        ("tap", [began(0), ended(0.1)], ["tap"]),
        ("tap with jitter inside the slop", [began(0), moved(0.05, 3, -2), moved(0.08, -4, 3), ended(0.1, 2, 1)], ["tap"]),
        ("two-finger tap", [began(0, fingers: 2), ended(0.1, fingers: 2)], ["twoFingerTap"]),
        ("second finger lands late: two-finger tap", [began(0), moved(0.03, 1, 0, fingers: 2), ended(0.1, 1, 0, fingers: 2)], ["twoFingerTap"]),
        ("three-finger tap: nothing", [began(0, fingers: 3), ended(0.1, fingers: 3)], []),
        ("vertical drag", [began(0), moved(0.05, 0, 15), moved(0.1, 0, 60), ended(0.15, 0, 60)], ["scrollBegan", "scrollEnded"]),
        ("steep diagonal (60°) scrolls", [began(0), moved(0.05, 6, 10.4), ended(0.1, 6, 10.4)], ["scrollBegan", "scrollEnded"]),
        ("swipe left", [began(0), moved(0.05, -15, 2), moved(0.2, -70, 5), ended(0.3, -70, 5)], ["swipe(left,1)"]),
        ("swipe right", [began(0), moved(0.05, 15, 0), moved(0.2, 80, 0), ended(0.3, 80, 0)], ["swipe(right,1)"]),
        ("shallow diagonal (25°) swipes", [began(0), moved(0.05, 13.6, -6.3), moved(0.3, 63, -29), ended(0.4, 63, -29)], ["swipe(right,1)"]),
        ("two-finger swipe left", [began(0, fingers: 2), moved(0.05, -15, 0, fingers: 2), moved(0.2, -90, 0, fingers: 2), ended(0.3, -90, 0, fingers: 2)], ["swipe(left,2)"]),
        ("two-finger swipe right, second finger after the lock", [began(0), moved(0.05, 12, 0), moved(0.1, 40, 0, fingers: 2), moved(0.3, 90, 0, fingers: 2), ended(0.35, 90, 0, fingers: 2)], ["swipe(right,2)"]),
        ("three-finger swipe: nothing", [began(0, fingers: 3), moved(0.05, -15, 0, fingers: 3), moved(0.2, -90, 0, fingers: 3), ended(0.3, -90, 0, fingers: 3)], []),
        ("horizontal drag too short and slow", [began(0), moved(0.1, -15, 0), moved(1.0, -40, 0), moved(1.5, -40, 0), ended(1.6, -40, 0)], []),
        ("short fast flick", [began(0), moved(0.02, -12, 0), moved(0.05, -35, 0), ended(0.06, -40, 0)], ["swipe(left,1)"]),
        ("flick back towards the start: no swipe", [began(0), moved(0.1, -50, 0), moved(0.5, -55, 0), moved(0.55, -35, 0), ended(0.56, -32, 0)], []),
        ("swipe dragged back past zero", [began(0), moved(0.05, -20, 0), moved(0.2, -50, 0), moved(0.5, 70, 0), ended(0.6, 70, 0)], ["swipe(right,1)"]),
        ("ambiguous diagonal ends before a lock: nothing", [began(0), moved(0.05, 11.5, 9.6), ended(0.1, 11.5, 9.6)], []),
    ]

    @Test(arguments: 0..<table.count) func classification(_ index: Int) {
        let (name, samples, expected) = Self.table[index]
        #expect(kinds(run(samples)) == expected, "\(name)")
    }

    @Test func gestureMapping() {
        #expect(GestureEvent.swipe(.left, fingers: 1).gesture == .swipeLeft)
        #expect(GestureEvent.swipe(.right, fingers: 1).gesture == .swipeRight)
        #expect(GestureEvent.swipe(.left, fingers: 2).gesture == .twoFingerSwipeLeft)
        #expect(GestureEvent.swipe(.right, fingers: 2).gesture == .twoFingerSwipeRight)
        #expect(GestureEvent.tap(origin).gesture == .tap)
        #expect(GestureEvent.doubleTap(origin).gesture == .doubleTap)
        #expect(GestureEvent.twoFingerTap(origin).gesture == .twoFingerTap)
        #expect(GestureEvent.longPress(origin).gesture == .longPress)
        #expect(GestureEvent.scrollEnded.gesture == nil)
        #expect(TerminalGesture.allCases.map(\.rawValue) == [
            "swipe_left", "swipe_right", "two_finger_swipe_left", "two_finger_swipe_right",
            "tap", "double_tap", "two_finger_tap", "long_press",
        ])
    }
}

@Suite struct DirectionLockTests {
    @Test func noDecisionInsideTheSlop() {
        var r = GestureRecognizer()
        _ = r.handle(began(0))
        #expect(r.handle(moved(0.05, 0, 9)) == [])
        #expect(r.currentLock == .undecided)
        #expect(r.handle(moved(0.06, 0, 10)) == [
            .scrollBegan(location: origin, timestamp: 0.06), .scrollChanged(deltaY: 10, timestamp: 0.06),
        ])
        #expect(r.currentLock == .vertical)
    }

    @Test func verticalLockNeverSwitchesToHorizontal() {
        var r = GestureRecognizer()
        let events = run(&r, [
            began(0), moved(0.05, 2, 12), moved(0.1, 80, 20), moved(0.2, 200, 25), ended(0.3, 200, 25),
        ])
        #expect(kinds(events) == ["scrollBegan", "scrollEnded"])
        #expect(scrollTotal(events) == 25, "all vertical travel, including before the lock, is reported once")
    }

    @Test func horizontalLockNeverScrolls() {
        let events = run([began(0), moved(0.05, -12, 1), moved(0.1, -20, 80), moved(0.2, -70, 150), ended(0.3, -70, 150)])
        #expect(kinds(events) == ["swipe(left,1)"])
    }

    @Test func ambiguousDiagonalWaitsThenTakesTheDominantAxis() {
        // 40° from horizontal: undecided until the forced-lock distance, then horizontal.
        var r = GestureRecognizer()
        _ = r.handle(began(0))
        #expect(r.handle(moved(0.05, 11.5, 9.6)) == [])  // 15 pt
        #expect(r.currentLock == .undecided)
        #expect(r.handle(moved(0.1, 22.2, 18.6)) == [])  // 29 pt
        #expect(r.currentLock == .undecided)
        _ = r.handle(moved(0.15, 26.8, 22.5))  // 35 pt
        #expect(r.currentLock == .horizontal)

        // 47°: vertical at the forced distance.
        var v = GestureRecognizer()
        _ = v.handle(began(0))
        _ = v.handle(moved(0.05, 10.2, 11))
        #expect(v.currentLock == .undecided)
        #expect(kinds(v.handle(moved(0.1, 23.9, 25.6))) == ["scrollBegan"])
    }

    @Test func jitterBeforeCommitCancelsOut() {
        // Back-and-forth wiggle, then a clean vertical drag: decided on total translation.
        let events = run([
            began(0), moved(0.02, 6, 0), moved(0.04, -5, 2), moved(0.06, 7, -1), moved(0.08, 1, 6), moved(0.1, 1, 14),
            moved(0.2, 2, 50), ended(0.25, 2, 50),
        ])
        #expect(kinds(events) == ["scrollBegan", "scrollEnded"])
        #expect(scrollTotal(events) == 50)
    }

    @Test func cancelledDuringScrollEndsScrollOnly() {
        var r = GestureRecognizer()
        let events = run(&r, [began(0), moved(0.05, 0, 20), TouchSample(.cancelled, location: origin, timestamp: 0.1)])
        #expect(kinds(events) == ["scrollBegan", "scrollEnded"])
        #expect(run([began(0), TouchSample(.cancelled, location: origin, timestamp: 0.1)]) == [])
        let swipe = run([began(0), moved(0.05, -70, 0), TouchSample(.cancelled, location: origin, timestamp: 0.1)])
        #expect(swipe == [])
    }
}

@Suite struct TapTimingTests {
    @Test func singleTapWaitsForTheDoubleTapWindow() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        #expect(run(&r, [began(0), ended(0.1)]) == [])
        #expect(r.nextDeadline == 0.1 + 0.35)
        #expect(r.advance(to: 0.44) == [])
        #expect(r.advance(to: 0.45) == [.tap(origin)])
        #expect(r.nextDeadline == nil)
    }

    @Test func doubleTap() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        let events = run(&r, [began(0), ended(0.1), began(0.3, at: p(110, 205)), ended(0.4)])
        #expect(events == [.doubleTap(origin)])
        #expect(r.advance(to: 10) == [])
    }

    @Test func secondTapStillDownPastTheWindowIsADoubleTap() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        _ = run(&r, [began(0), ended(0.1), began(0.4)])
        #expect(r.advance(to: 0.5) == [], "the pending tap waits while its candidate is down")
        #expect(r.handle(ended(0.55)) == [.doubleTap(origin)])
    }

    @Test func slowSecondTapIsTwoTaps() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        let events = run(&r, [began(0), ended(0.1), began(0.5), ended(0.6)])
        #expect(events == [.tap(origin)])
        #expect(r.advance(to: 1.0) == [.tap(origin)])
    }

    @Test func farSecondTapIsTwoTaps() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        let far = p(300, 200)
        let events = run(&r, [began(0), ended(0.1), began(0.2, at: far), ended(0.25)])
        #expect(events == [.tap(origin)])
        #expect(r.advance(to: 1) == [.tap(far)])
    }

    @Test func secondTouchThatScrollsReportsTheFirstTapFirst() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        let events = run(&r, [began(0), ended(0.1), began(0.2), moved(0.25, 0, 30), ended(0.3, 0, 30)])
        #expect(kinds(events) == ["tap", "scrollBegan", "scrollEnded"])
    }

    @Test func secondTouchThatBecomesATwoFingerTapReportsTheFirstTapFirst() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        let events = run(&r, [began(0), ended(0.1), began(0.2), moved(0.22, 1, 0, fingers: 2), ended(0.3, 1, 0, fingers: 2)])
        #expect(events == [.tap(origin), .twoFingerTap(origin)])
        #expect(r.advance(to: 5) == [])
    }

    @Test func tapWithDoubleTapDisabledIsImmediate() {
        var r = GestureRecognizer(doubleTapEnabled: false)
        #expect(run(&r, [began(0), ended(0.1)]) == [.tap(origin)])
        #expect(run(&r, [began(0.2), ended(0.3)]) == [.tap(origin)], "no double tap")
        #expect(r.nextDeadline == nil)
    }
}

@Suite struct LongPressTests {
    @Test func firesAfterTheDurationViaAdvance() {
        var r = GestureRecognizer()
        _ = r.handle(began(1))
        #expect(r.nextDeadline == 1.5)
        #expect(r.advance(to: 1.49) == [])
        #expect(r.advance(to: 1.5) == [.longPress(origin)])
        // The rest of the gesture is ignored.
        #expect(r.handle(moved(1.6, 0, 80)) == [])
        #expect(r.handle(ended(1.7, 0, 80)) == [])
        #expect(r.nextDeadline == nil)
    }

    @Test func firesFromALateSampleWithoutATimer() {
        var r = GestureRecognizer()
        _ = r.handle(began(0))
        #expect(r.handle(moved(0.6, 2, 2)) == [.longPress(origin)])
        var s = GestureRecognizer()
        _ = s.handle(began(0))
        #expect(s.handle(ended(0.7)) == [.longPress(origin)], "held still and lifted after the duration: long press, not tap")
    }

    @Test func movementOrSecondFingerPreventsIt() {
        var r = GestureRecognizer()
        _ = run(&r, [began(0), moved(0.2, 0, 12)])
        #expect(r.advance(to: 1) == [])
        var two = GestureRecognizer()
        _ = run(&two, [began(0, fingers: 2)])
        #expect(two.nextDeadline == nil)
        #expect(two.advance(to: 1) == [])
    }

    @Test func pendingTapIsReportedBeforeALongPress() {
        var r = GestureRecognizer(doubleTapEnabled: true)
        _ = run(&r, [began(0), ended(0.1), began(0.2)])
        #expect(r.advance(to: 0.7) == [.tap(origin), .longPress(origin)])
    }
}
