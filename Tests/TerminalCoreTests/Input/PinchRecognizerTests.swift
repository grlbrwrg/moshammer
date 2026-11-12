import TerminalCore
import Testing

private func p(_ x: Double, _ y: Double) -> GesturePoint { GesturePoint(x: x, y: y) }

/// Two fingers, ids 1 and 2, moved together through a list of positions.
private struct Script {
    var recognizer = PinchRecognizer()
    var events: [PinchRecognizer.Event] = []

    mutating func down(_ a: GesturePoint, _ b: GesturePoint) {
        add(recognizer.began([(1, a)]))
        add(recognizer.began([(2, b)]))
    }

    mutating func move(_ a: GesturePoint, _ b: GesturePoint) {
        add(recognizer.moved([(1, a), (2, b)]))
    }

    mutating func up() {
        add(recognizer.ended([1]))
        add(recognizer.ended([2]))
    }

    private mutating func add(_ event: PinchRecognizer.Event?) {
        if let event { events.append(event) }
    }
}

/// The recogniser behind a reference, so that its mutating calls can sit inside `#expect`.
private final class Pinch {
    private var recognizer = PinchRecognizer()
    var isPinching: Bool { recognizer.isPinching }
    var ownsSequence: Bool { recognizer.ownsSequence }
    func began(_ touches: [(id: Int, location: GesturePoint)]) -> PinchRecognizer.Event? { recognizer.began(touches) }
    func moved(_ touches: [(id: Int, location: GesturePoint)]) -> PinchRecognizer.Event? { recognizer.moved(touches) }
    func ended(_ ids: [Int]) -> PinchRecognizer.Event? { recognizer.ended(ids) }
    func cancelled() -> PinchRecognizer.Event? { recognizer.cancelled() }
}

@Suite struct PinchRecognizerTests {
    @Test func spreadingFingersBeginAPinchAndScaleFromThere() {
        var s = Script()
        s.down(p(100, 300), p(200, 300))            // 100 apart
        s.move(p(95, 300), p(205, 300))             // 110: not yet
        #expect(s.events.isEmpty)
        #expect(!s.recognizer.ownsSequence)
        s.move(p(87, 300), p(213, 300))             // 126: spread 26
        #expect(s.events == [.began])
        #expect(s.recognizer.isPinching)
        #expect(s.recognizer.ownsSequence)
        s.move(p(24, 300), p(276, 300))             // 252 = 2 × 126
        #expect(s.events.last == .changed(scale: 2))
        s.move(p(118.5, 300), p(181.5, 300))        // 63 = 0.5 × 126
        #expect(s.events.last == .changed(scale: 0.5))
        s.up()
        #expect(s.events.last == .ended)
        #expect(s.events.filter { $0 == .ended }.count == 1)
        #expect(!s.recognizer.isPinching)
        #expect(!s.recognizer.ownsSequence)
    }

    @Test func pinchingInBegins() {
        var s = Script()
        s.down(p(60, 200), p(260, 400))
        s.move(p(80, 220), p(240, 380))             // distance shrinks by ~57, midpoint fixed
        #expect(s.events == [.began])
    }

    @Test func twoFingerScrollNeverBecomesAPinch() {
        var s = Script()
        s.down(p(100, 300), p(200, 300))
        for step in 1...40 {
            // Scrolling down 10 pt per sample, with the fingers wobbling ±6 pt in distance.
            let wobble = step.isMultiple(of: 2) ? 3.0 : -3.0
            s.move(p(100 - wobble, 300 + Double(step) * 10), p(200 + wobble, 300 + Double(step) * 10))
        }
        // Late in the scroll the fingers drift far apart: still a scroll.
        s.move(p(60, 700), p(260, 700))
        s.up()
        #expect(s.events.isEmpty)
        #expect(!s.recognizer.ownsSequence)
    }

    @Test func twoFingerSwipeIsNotAPinch() {
        var s = Script()
        s.down(p(100, 300), p(180, 320))
        for step in 1...10 { s.move(p(100 + Double(step) * 12, 300), p(180 + Double(step) * 12, 320)) }
        s.up()
        #expect(s.events.isEmpty)
    }

    @Test func spreadMustDominateTheTravel() {
        // The fingers move apart by 26 pt while the midpoint travels 25 pt: a sloppy scroll.
        var s = Script()
        s.down(p(100, 300), p(200, 300))
        s.move(p(100, 312), p(226, 338))
        #expect(s.events.isEmpty)
        // With little travel the same spread is a pinch.
        var t = Script()
        t.down(p(100, 300), p(200, 300))
        t.move(p(90, 302), p(216, 302))
        #expect(t.events == [.began])
    }

    @Test func twoFingerTapIsNotAPinch() {
        var s = Script()
        s.down(p(100, 300), p(200, 300))
        s.move(p(101, 301), p(199, 300))
        s.up()
        #expect(s.events.isEmpty)
    }

    @Test func oneFingerAndThreeFingersAreIgnored() {
        let r = Pinch()
        #expect(r.began([(1, p(10, 10))]) == nil)
        #expect(r.moved([(1, p(200, 200))]) == nil)
        #expect(r.ended([1]) == nil)

        #expect(r.began([(1, p(100, 300)), (2, p(200, 300)), (3, p(300, 300))]) == nil)
        #expect(r.moved([(1, p(0, 300)), (2, p(200, 300)), (3, p(400, 300))]) == nil)
        #expect(r.ended([3]) == nil)
        // Back to two fingers of the same sequence: still no pinch.
        #expect(r.moved([(1, p(0, 300)), (2, p(400, 300))]) == nil)
        #expect(r.ended([1, 2]) == nil)
        #expect(!r.ownsSequence)
    }

    @Test func aThirdFingerEndsThePinchAndTheSequenceStaysOwned() {
        let r = Pinch()
        _ = r.began([(1, p(100, 300)), (2, p(200, 300))])
        #expect(r.moved([(1, p(70, 300)), (2, p(230, 300))]) == .began)
        #expect(r.began([(3, p(150, 400))]) == .ended)
        #expect(!r.isPinching)
        // Fingers are still down: their touches stay away from the other recogniser.
        #expect(r.ownsSequence)
        #expect(r.moved([(1, p(0, 300))]) == nil)
        #expect(r.ended([1, 3]) == nil)
        #expect(r.ownsSequence)
        #expect(r.ended([2]) == nil)
        #expect(!r.ownsSequence)
    }

    @Test func liftingOneFingerEndsThePinch() {
        let r = Pinch()
        _ = r.began([(1, p(100, 300)), (2, p(200, 300))])
        #expect(r.moved([(1, p(70, 300)), (2, p(230, 300))]) == .began)
        #expect(r.ended([2]) == .ended)
        #expect(r.ownsSequence)
        // The remaining finger moving, or a new second finger, does not start another pinch.
        #expect(r.moved([(1, p(10, 300))]) == nil)
        #expect(r.began([(5, p(300, 300))]) == nil)
        #expect(r.moved([(1, p(0, 300)), (5, p(400, 300))]) == nil)
        #expect(r.ended([1, 5]) == nil)
        #expect(!r.ownsSequence)
    }

    @Test func cancelEndsAPinchAndResets() {
        let r = Pinch()
        _ = r.began([(1, p(100, 300)), (2, p(200, 300))])
        #expect(r.cancelled() == nil)
        _ = r.began([(1, p(100, 300)), (2, p(200, 300))])
        #expect(r.moved([(1, p(70, 300)), (2, p(230, 300))]) == .began)
        #expect(r.cancelled() == .ended)
        #expect(!r.ownsSequence)
        // A fresh sequence works again.
        _ = r.began([(7, p(100, 300)), (8, p(200, 300))])
        #expect(r.moved([(7, p(70, 300)), (8, p(230, 300))]) == .began)
    }

    @Test func fingersTooCloseTogetherAreNotMeasured() {
        let r = Pinch()
        _ = r.began([(1, p(100, 300)), (2, p(110, 300))])
        #expect(r.moved([(1, p(60, 300)), (2, p(150, 300))]) == nil)
    }
}
