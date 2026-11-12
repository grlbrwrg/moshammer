#if canImport(UIKit)
import QuartzCore
import SessionKit
import TerminalCore
import UIKit

/// Touch handling: raw touches → `TouchTracker` → `GestureRecognizer`
/// (TerminalCore, tested on Linux) → scrolling, swipe/tap actions and links.
///
/// ## Why raw touches on the view, not UIKit recognisers
/// The classification (direction lock, swipe/flick thresholds, tap vs double
/// tap vs long press) is one tested state machine. Feeding it from
/// `touchesBegan/Moved/Ended/Cancelled` needs no recogniser dependencies, no
/// `UIGestureRecognizerSubclass`, and nothing that could delay or swallow
/// touches of the keyboard or the key bar (separate views). The only UIKit
/// recogniser left on the view is the three-finger HUD tap: when it fires,
/// UIKit cancels our touches, which the classifier treats as "nothing
/// happened". System edge gestures also arrive as cancelled touches.
extension TerminalView {
    enum TouchPhase {
        case began, moved, ended, cancelled
    }

    /// The clock of `UITouch.timestamp`.
    private var touchClock: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func touchesChanged(_ touches: Set<UITouch>, phase: TouchPhase) {
        // A selection handle (or the drag after "Select text") owns its touch: neither a
        // pinch nor a gesture (TerminalView+Selection).
        if selectionOwnsTouches(touches, phase: phase) { return }
        // A pinch owns its touches from the moment it is recognised until every finger is up.
        if handlePinch(touches, phase: phase) { return }
        let list = touches.map { touch -> TouchTracker.Touch in
            let point = touch.location(in: self)
            return TouchTracker.Touch(
                id: ObjectIdentifier(touch).hashValue, location: GesturePoint(x: Double(point.x), y: Double(point.y)))
        }
        let time = touches.map(\.timestamp).max() ?? touchClock

        let sample: TouchSample?
        var releaseVelocity: Double?
        switch phase {
        case .began:
            // A finger on the glass stops the momentum at once.
            stopMomentum(endScroll: true)
            sample = touchTracker.began(list, at: time)
        case .moved:
            sample = touchTracker.moved(list, at: time)
        case .ended:
            sample = touchTracker.ended(list, at: time)
            if sample?.phase == .ended { releaseVelocity = touchTracker.verticalVelocity(at: time) }
        case .cancelled:
            sample = touchTracker.cancelled(at: time)
        }
        guard let sample else { return }
        dispatch(gestures.handle(sample), releaseVelocity: releaseVelocity)
        // The finger of a long press that selected a word goes on to extend the selection.
        selectionFollows(sample)
        scheduleGestureDeadline()
    }

    // MARK: Pinch (text size)

    /// Feeds `PinchRecognizer` (TerminalCore, tested on Linux). It sees every touch; the
    /// gesture recogniser sees them too until a pinch begins. A pinch needs the finger
    /// distance to change clearly more than the fingers travel together, so two-finger
    /// scrolling, swipes and taps never get here.
    ///
    /// The size follows the fingers in half-point steps. It is applied to this view at once
    /// and reported to the owner, who keeps it for the session (ADR 0013). The grid resize
    /// that follows is debounced by `scheduleGridUpdate`, as on rotation.
    ///
    /// - Returns: the touches belong to a pinch and must not reach the gesture recogniser.
    private func handlePinch(_ touches: Set<UITouch>, phase: TouchPhase) -> Bool {
        let owned = pinch.ownsSequence
        let list = touches.map { touch -> (id: Int, location: GesturePoint) in
            let point = touch.location(in: self)
            return (ObjectIdentifier(touch).hashValue, GesturePoint(x: Double(point.x), y: Double(point.y)))
        }
        let event: PinchRecognizer.Event?
        switch phase {
        case .began: event = pinch.began(list)
        case .moved: event = pinch.moved(list)
        case .ended: event = pinch.ended(list.map(\.id))
        case .cancelled: event = pinch.cancelled()
        }
        switch event {
        case .began:
            // Whatever the two fingers did so far is dropped: no tap, no swipe, no momentum.
            stopMomentum(endScroll: true)
            if let sample = touchTracker.cancelled(at: touchClock) {
                dispatch(gestures.handle(sample), releaseVelocity: nil)
                selectionFollows(sample)
            }
            scheduleGestureDeadline()
            pinchStartSize = Double(fontSize)
        case .changed(let scale):
            let size = CGFloat(FontSizing.pinched(from: pinchStartSize, scale: scale))
            if size != fontSize {
                setFont(fontChoice, size: size)
                onPinchFontSize?(size, false)
            }
        case .ended:
            if Double(fontSize) != pinchStartSize { onPinchFontSize?(fontSize, true) }
        case nil:
            break
        }
        return owned || pinch.ownsSequence
    }

    /// Ends whatever gesture is in progress without reporting it (app going
    /// to the background).
    func cancelGesture() {
        _ = pinch.cancelled()
        if let sample = touchTracker.cancelled(at: touchClock) {
            dispatch(gestures.handle(sample), releaseVelocity: nil)
        }
        // A selection drag ends with its touch; the selection itself stays.
        finishSelectionDrag()
        scheduleGestureDeadline()
    }

    // MARK: Deadlines (long press, delayed single tap)

    /// Arms a timer for the recogniser's next deadline, so a long press fires
    /// while the finger rests and a single tap fires when no second tap came.
    private func scheduleGestureDeadline() {
        gestureTimer?.invalidate()
        gestureTimer = nil
        guard let deadline = gestures.nextDeadline else { return }
        // Never zero: if our clock is a hair behind the touch clock the
        // deadline is simply checked again a few milliseconds later.
        let delay = max(0.005, deadline - touchClock)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.gestureDeadlinePassed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        gestureTimer = timer
    }

    private func gestureDeadlinePassed() {
        gestureTimer = nil
        dispatch(gestures.advance(to: touchClock), releaseVelocity: nil)
        scheduleGestureDeadline()
    }

    // MARK: Events

    private func dispatch(_ events: [GestureEvent], releaseVelocity: Double?) {
        for event in events {
            // While a selection exists, swipes and the other mapped gestures are off
            // (`SelectionRules.suppresses`); scrolling, taps and long presses go on.
            if isSelecting, SelectionRules.suppresses(event) { continue }
            switch event {
            case .scrollBegan(let location, _):
                if isSelecting { dismissSelectionMenu() }
                stopMomentum(endScroll: true)
                momentumCell = cell(at: location)
                withInput(isScroll: true) {
                    $0.scrollBegan(at: CACurrentMediaTime())
                    return []
                }
            case .scrollChanged(let deltaY, _):
                scroll(by: deltaY)
            case .scrollEnded:
                // Keep scrolling with the release velocity and slow down, like a
                // scroll view. The scroll gesture ends when the momentum does.
                if let releaseVelocity, momentum.start(velocity: releaseVelocity, at: CACurrentMediaTime()) {
                    startMomentumLink()
                } else {
                    endScroll()
                }
                // The selection's menu comes back when the finger is up.
                if isSelecting { presentSelectionMenu() }
            case .tap(let point):
                tapped(at: point)
            case .longPress(let point):
                longPressed(at: point)
            case .doubleTap, .twoFingerTap, .swipe:
                if let gesture = event.gesture, let action = gestureActions[gesture] { perform(action) }
            }
        }
    }

    /// A single tap: a link under the finger opens; otherwise the gesture
    /// map's action, and without one the keyboard comes up.
    private func tapped(at point: GesturePoint) {
        if isSelecting {
            // Inside the selection: its menu. Outside: the selection ends. Nothing else.
            selectionTapped(at: point)
        } else if let request = linkRequest(at: point, trigger: .tap) {
            onLink?(request)
        } else if let action = gestureActions[.tap] {
            perform(action)
        } else {
            becomeFirstResponder()
        }
    }

    /// A long press: the link sheet on a link; otherwise the word under the finger is
    /// selected, and on an empty cell the gesture map's action runs
    /// (`SelectionRules.longPress`, ADR 0016).
    private func longPressed(at point: GesturePoint) {
        if let request = linkRequest(at: point, trigger: .longPress) {
            longPressHaptic.impactOccurred()
            onLink?(request)
            return
        }
        let textPoint = textPoint(near: point)
        switch SelectionRules.longPress(
            onText: textPoint != nil, hasMappedAction: gestureActions[.longPress] != nil, isSelecting: isSelecting)
        {
        case .selectWord:
            if let textPoint, beginWordSelection(at: textPoint) { longPressHaptic.impactOccurred() }
        case .mappedAction:
            if let action = gestureActions[.longPress] {
                longPressHaptic.impactOccurred()
                perform(action)
            }
        case .nothing:
            break
        }
    }

    /// Where the text under a finger is: at the point itself, or, as for links, in the row
    /// just above or below when the finger sits in the upper or lower part of a row without
    /// text. `nil` when there is none (a blank cell or a space).
    private func textPoint(near point: GesturePoint) -> GesturePoint? {
        guard let engine = pump?.engine else { return nil }
        let cellHeight = Double(renderer.metrics.cellHeight)
        var tried: [Int] = []
        for offset in [0, -0.4, 0.4] {
            let candidate = GesturePoint(x: point.x, y: point.y + offset * cellHeight)
            let (column, row) = cell(at: candidate)
            guard !tried.contains(row) else { continue }
            tried.append(row)
            if SelectionRules.hasText(atColumn: column, in: engine.text(inViewportRows: row..<row + 1).first) {
                return candidate
            }
        }
        return nil
    }

    /// The viewport cell under a point, clamped to the grid.
    func cell(at point: GesturePoint) -> (column: Int, row: Int) {
        let metrics = renderer.metrics
        let grid = appliedGrid ?? TerminalSize(cols: 1, rows: 1)
        let column = min(max(0, Int(point.x / Double(metrics.cellWidth))), grid.cols - 1)
        let row = min(max(0, Int(point.y / Double(metrics.cellHeight))), grid.rows - 1)
        return (column, row)
    }

    // MARK: Scrolling and momentum

    /// One vertical delta (points, positive = finger down) through the
    /// profile's scroll mode.
    private func scroll(by deltaY: Double) {
        let now = CACurrentMediaTime()
        let cellHeight = Double(renderer.metrics.cellHeight)
        let (column, row) = momentumCell
        withInput(isScroll: true) {
            $0.scrollChanged(deltaY: deltaY, at: now, cellHeight: cellHeight, column: column, row: row)
        }
    }

    private func endScroll() {
        withInput(isScroll: true) {
            $0.scrollEnded()
            return []
        }
    }

    private func startMomentumLink() {
        momentumLink?.invalidate()
        let link = CADisplayLink(target: MomentumLinkProxy(self), selector: #selector(MomentumLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    fileprivate func momentumLinkFired() {
        guard let delta = momentum.advance(to: CACurrentMediaTime()) else {
            stopMomentum(endScroll: true)
            return
        }
        scroll(by: delta)
        if !momentum.isActive { stopMomentum(endScroll: true) }
    }

    /// Stops a running momentum scroll (finger down again, view going away).
    func stopMomentum(endScroll: Bool) {
        guard momentumLink != nil || momentum.isActive else { return }
        momentum.cancel()
        momentumLink?.invalidate()
        momentumLink = nil
        if endScroll { self.endScroll() }
    }
}

@MainActor
private final class MomentumLinkProxy: NSObject {
    private weak var view: TerminalView?

    init(_ view: TerminalView) {
        self.view = view
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.momentumLinkFired()
    }
}
#endif
