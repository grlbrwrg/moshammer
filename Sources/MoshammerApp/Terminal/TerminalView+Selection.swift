#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import TerminalCore
import UIKit

/// Where the terminal view is in a text selection (ADR 0016).
struct TerminalSelectionState {
    enum Mode {
        case off
        /// "Select text" from the ⋯ menu: nothing is selected yet, the next drag selects.
        case armed
        /// A selection exists (in the engine) and is shown.
        case active
    }

    enum Drag: Equatable {
        case none
        /// The first touch after "Select text", before it moved: where it went down.
        case armedTouch(touch: Int, start: GesturePoint)
        /// The selection grows from its anchor to the finger. `touch` is `nil` for the
        /// finger of the long press that started the selection (its touches still run
        /// through the gesture recogniser, which ignores the rest of a long press), and the
        /// touch's identity for a drag this file owns (after "Select text").
        case extending(touch: Int?)
        /// A handle follows the finger. `offset` is the finger's position minus the
        /// handle's grip point when it was grabbed.
        case handle(SelectionEnd, touch: Int, offset: GesturePoint)
    }

    var mode = Mode.off
    var drag = Drag.none
    /// What the overlay shows, and the geometry it was laid out with.
    var shown: TerminalSelection?
    var shownLayout: SelectionLayout?
    /// The finger's last position in a drag (re-applied while auto-scrolling).
    var dragPoint: GesturePoint?
}

/// Text selection: a thin layer over the engine's selection (`TerminalEngine`, tracked by
/// libghostty), the geometry (`TerminalCore.SelectionLayout`) and the rules
/// (`SessionKit.SelectionRules`), all tested on Linux.
///
/// - **Start:** a long press on text selects the word (`TerminalView+Gestures` asks
///   `SelectionRules.longPress`); "Select text" in a link's sheet selects the link;
///   "Select text" in the ⋯ menu arms a drag.
/// - **Adjust:** the long-press finger extends the selection cell by cell while it stays
///   down; afterwards two handles do. A drag near the top or bottom edge scrolls the local
///   scrollback.
/// - **Menu:** the system edit menu, whenever a selection exists and no finger is down.
/// - **End:** Copy, a tap outside, anything typed (see `withInput`), a session switch, or
///   the engine dropping the selection (resize, screen switch).
///
/// The selection is local. Nothing in this file writes to the transport, so the remote
/// program never sees a mouse event from it. The selected text is terminal content: it
/// goes to the pasteboard on Copy and nowhere else.
extension TerminalView {
    var isSelecting: Bool { selectionState.mode != .off }

    var selectionLayout: SelectionLayout {
        let metrics = renderer.metrics
        return SelectionLayout(
            grid: pump?.engine.size ?? appliedGrid ?? TerminalSize(cols: 1, rows: 1),
            cellWidth: Double(metrics.cellWidth), cellHeight: Double(metrics.cellHeight))
    }

    // MARK: Entering

    /// "Select text" in the ⋯ menu: the next drag selects (for when a long press is not at
    /// hand). With a selection already there, its menu comes back.
    func armSelection() {
        guard pump != nil else { return }
        if selectionState.mode == .active {
            presentSelectionMenu()
            return
        }
        selectionState.mode = .armed
        showToast("Drag over the text to select it.\nTap to cancel.")
    }

    /// A long press on text: the word under the finger. The finger is still down and
    /// extends the selection until it lifts. `false` when there is no word there.
    func beginWordSelection(at point: GesturePoint) -> Bool {
        guard let engine = pump?.engine else { return false }
        let cell = selectionLayout.cell(at: point)
        guard engine.selectWord(atViewportColumn: cell.column, row: cell.row) else { return false }
        dismissSelectionMenu()
        selectionState.mode = .active
        selectionState.drag = touchTracker.isTracking ? .extending(touch: nil) : .none
        selectionState.dragPoint = nil
        refreshSelectionOverlay()
        if selectionState.drag == .none { presentSelectionMenu() }
        return true
    }

    /// "Select text" in a link's sheet: the link's cells.
    func selectLink(_ link: TerminalLink) {
        guard let engine = pump?.engine, let range = SelectionRules.selection(for: link), engine.setSelection(range)
        else { return }
        selectionState.mode = .active
        selectionState.drag = .none
        refreshSelectionOverlay()
        presentSelectionMenu()
    }

    // MARK: Leaving

    /// Leaves selection mode and drops the selection. Safe to call at any time.
    func endSelection() {
        guard isSelecting || selectionState.shown != nil else { return }
        stopSelectionAutoScroll()
        dismissSelectionMenu()
        pump?.engine.clearSelection()
        selectionState = TerminalSelectionState()
        selectionOverlay.update(selection: nil, layout: selectionLayout)
    }

    // MARK: Showing

    /// Brings the overlay in line with the engine's selection. Called after every change
    /// made here, after a drawn frame (output may have moved or ended the selection) and
    /// after layout. The layers are touched only when the selection or the grid changed.
    func refreshSelectionOverlay() {
        guard selectionState.mode == .active else { return }
        guard let current = pump?.engine.selection else {
            // The engine dropped it: the grid was resized, the program switched screens,
            // or the selected text is gone for good.
            endSelection()
            return
        }
        let layout = selectionLayout
        guard current != selectionState.shown || layout != selectionState.shownLayout else { return }
        selectionState.shown = current
        selectionState.shownLayout = layout
        selectionOverlay.update(selection: current, layout: layout)
        if selectionMenuVisible {
            // The text moved under the menu (scrolling, output).
            if layout.boundingRect(for: current) == nil {
                dismissSelectionMenu()
            } else {
                selectionMenu?.updateVisibleMenuPosition(animated: false)
            }
        }
    }

    // MARK: Touches this file owns

    /// A handle drag, and the drag that starts a selection after "Select text", take
    /// their touch away from the pinch and gesture recognisers.
    ///
    /// - Returns: the touches were handled here.
    func selectionOwnsTouches(_ touches: Set<UITouch>, phase: TouchPhase) -> Bool {
        let owned: Int? =
            switch selectionState.drag {
            case .armedTouch(let touch, _): touch
            case .extending(let touch): touch
            case .handle(_, let touch, _): touch
            case .none: nil
            }
        if let owned {
            // Other fingers do nothing while a selection drag is in progress.
            if let touch = touches.first(where: { ObjectIdentifier($0).hashValue == owned }) {
                ownedTouchChanged(touch, phase: phase)
            }
            return true
        }
        guard phase == .began, selectionState.drag == .none, isSelecting, !touchTracker.isTracking,
            !pinch.ownsSequence, touches.count == 1, let touch = touches.first
        else { return false }
        let point = Self.gesturePoint(touch.location(in: self))
        let id = ObjectIdentifier(touch).hashValue

        switch selectionState.mode {
        case .armed:
            stopMomentum(endScroll: true)
            selectionState.drag = .armedTouch(touch: id, start: point)
            return true
        case .active:
            let layout = selectionLayout
            guard let shown = selectionState.shown, let end = layout.handle(at: point, of: shown),
                let grip = layout.handleGrip(end, of: shown)
            else { return false }
            stopMomentum(endScroll: true)
            dismissSelectionMenu()
            selectionState.drag = .handle(
                end, touch: id, offset: GesturePoint(x: point.x - grip.x, y: point.y - grip.y))
            selectionState.dragPoint = point
            return true
        case .off:
            return false
        }
    }

    private func ownedTouchChanged(_ touch: UITouch, phase: TouchPhase) {
        let point = Self.gesturePoint(touch.location(in: self))
        switch (selectionState.drag, phase) {
        case (.armedTouch(let id, let start), .moved):
            // Past the tap slop: the selection begins where the finger went down.
            let distance = ((point.x - start.x) * (point.x - start.x) + (point.y - start.y) * (point.y - start.y))
                .squareRoot()
            guard distance >= gestures.thresholds.movementSlop, let engine = pump?.engine else { return }
            let cell = selectionLayout.cell(at: start)
            guard engine.setSelection(TerminalSelection(cell, cell)) else { return }
            selectionState.mode = .active
            selectionState.drag = .extending(touch: id)
            dragSelection(to: point)
        case (.armedTouch, .ended):
            // A tap: "Select text" is cancelled.
            endSelection()
        case (.armedTouch, .cancelled):
            selectionState.drag = .none
        case (_, .moved):
            dragSelection(to: point)
        case (_, .ended):
            dragSelection(to: point)
            finishSelectionDrag()
        case (_, .cancelled):
            finishSelectionDrag()
        case (_, .began):
            break
        }
    }

    // MARK: The long-press finger

    /// After the gesture recogniser reported a long press that selected a word, the rest
    /// of that touch extends the selection. Called with every sample of the sequence.
    func selectionFollows(_ sample: TouchSample) {
        guard selectionState.drag == .extending(touch: nil) else { return }
        switch sample.phase {
        case .began:
            break
        case .moved:
            dragSelection(to: sample.location)
        case .ended, .cancelled:
            finishSelectionDrag()
        }
    }

    // MARK: Dragging

    private func dragSelection(to point: GesturePoint) {
        selectionState.dragPoint = point
        applySelectionDrag()
        updateSelectionAutoScroll()
    }

    /// Moves the selection to the finger's last position (also after an auto-scroll step,
    /// when the finger rests but the text under it changed).
    private func applySelectionDrag() {
        guard let engine = pump?.engine, let point = selectionState.dragPoint else { return }
        let layout = selectionLayout
        switch selectionState.drag {
        case .extending:
            let cell = layout.cell(at: point)
            engine.extendSelection(toViewportColumn: cell.column, row: cell.row)
        case .handle(let end, let touch, let offset):
            let cell = layout.dragTarget(for: end, grip: GesturePoint(x: point.x - offset.x, y: point.y - offset.y))
            if let now = engine.moveSelection(end, toViewportColumn: cell.column, row: cell.row), now != end {
                // Dragged past the other end: the finger now holds that handle.
                selectionState.drag = .handle(now, touch: touch, offset: offset)
            }
        case .none, .armedTouch:
            return
        }
        refreshSelectionOverlay()
    }

    /// The finger lifted (or the touch was taken away): the selection stays, the menu shows.
    func finishSelectionDrag() {
        guard selectionState.drag != .none else { return }
        stopSelectionAutoScroll()
        selectionState.drag = .none
        selectionState.dragPoint = nil
        refreshSelectionOverlay()
        presentSelectionMenu()
    }

    // MARK: Auto-scroll

    private func updateSelectionAutoScroll() {
        guard autoScrollStep() != 0 else {
            stopSelectionAutoScroll()
            return
        }
        guard selectionAutoScrollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.selectionAutoScrollFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        selectionAutoScrollTimer = timer
    }

    private func autoScrollStep() -> Int {
        guard let engine = pump?.engine, let point = selectionState.dragPoint else { return 0 }
        switch selectionState.drag {
        case .extending, .handle: break
        case .none, .armedTouch: return 0
        }
        let edge = selectionLayout.autoScrollDirection(y: point.y, viewHeight: Double(bounds.height))
        return SelectionRules.autoScrollStep(edge: edge, mode: scrollConfiguration.mode, scrollbar: engine.scrollbar)
    }

    private func selectionAutoScrollFired() {
        let step = autoScrollStep()
        guard step != 0, let engine = pump?.engine else {
            stopSelectionAutoScroll()
            return
        }
        // The engine's own viewport scroll: the same call the scroll gesture ends in, but
        // not through the scroll translator, whose state belongs to the gesture.
        engine.scrollViewport(byRows: step)
        applySelectionDrag()
        refreshScrolledIndicator()
        wake()
    }

    func stopSelectionAutoScroll() {
        selectionAutoScrollTimer?.invalidate()
        selectionAutoScrollTimer = nil
    }

    // MARK: Taps while selecting

    /// A tap while a selection exists: inside it, the menu comes back; outside, the
    /// selection ends. Nothing else happens (no link opens, no gesture action runs, the
    /// keyboard stays as it is).
    func selectionTapped(at point: GesturePoint) {
        let cell = selectionLayout.cell(at: point)
        if selectionState.mode == .active, let shown = selectionState.shown,
            shown.contains(column: cell.column, row: cell.row)
        {
            presentSelectionMenu()
        } else {
            endSelection()
        }
    }

    // MARK: Menu

    /// Shows the edit menu at the selection. Not while a finger is down, and not while the
    /// selection is scrolled out of view.
    func presentSelectionMenu() {
        guard selectionState.mode == .active, selectionState.drag == .none, !touchTracker.isTracking,
            window != nil, let shown = selectionState.shown,
            let rect = selectionLayout.boundingRect(for: shown)
        else { return }
        let interaction: UIEditMenuInteraction
        if let existing = selectionMenu {
            interaction = existing
        } else {
            interaction = UIEditMenuInteraction(delegate: self)
            addInteraction(interaction)
            selectionMenu = interaction
        }
        let configuration = UIEditMenuConfiguration(
            identifier: nil, sourcePoint: CGPoint(x: rect.x + rect.width / 2, y: rect.y))
        interaction.presentEditMenu(with: configuration)
    }

    func dismissSelectionMenu() {
        // Unconditional: harmless without a menu, and right also for one that was asked for
        // a moment ago and is not up yet.
        selectionMenu?.dismissMenu()
    }

    /// Copy: the selected text goes to the pasteboard as an ordinary copy (no expiry,
    /// Universal Clipboard allowed, like an OSC 52 copy: ADR 0014). It is the user's own
    /// copy, so the profile's `clipboard_osc52` policy, which is about what a *remote
    /// program* may do, is not asked. The text is never logged or shown.
    func copySelection() {
        guard let text = pump?.engine.selectedText() else {
            endSelection()
            return
        }
        guard !text.isEmpty else {
            showToast("The selection is empty.")
            return
        }
        UIPasteboard.general.string = text
        endSelection()
        showToast(SelectionRules.copiedToast(text))
    }

    private func selectLineOfSelection() {
        guard let engine = pump?.engine, engine.selectLineOfSelection() else {
            showToast("This line is empty.")
            representSelectionMenu()
            return
        }
        refreshSelectionOverlay()
        representSelectionMenu()
    }

    private func selectVisibleScreen() {
        guard let engine = pump?.engine else { return }
        let size = engine.size
        engine.setSelection(
            TerminalSelection(
                SelectionPoint(column: 0, row: 0), SelectionPoint(column: size.cols - 1, row: size.rows - 1)))
        selectionState.mode = .active
        refreshSelectionOverlay()
        representSelectionMenu()
    }

    /// The menu again after one of its own actions changed the selection (the tap on the
    /// action dismissed it).
    private func representSelectionMenu() {
        DispatchQueue.main.async { [weak self] in self?.presentSelectionMenu() }
    }

    private static func gesturePoint(_ point: CGPoint) -> GesturePoint {
        GesturePoint(x: Double(point.x), y: Double(point.y))
    }

    // MARK: VoiceOver (PLAN M10): copy without a drag

    /// "Copy visible text" and "Copy last line", offered as custom actions on the terminal
    /// element instead of drag selection.
    var selectionAccessibilityActions: [UIAccessibilityCustomAction] {
        [
            UIAccessibilityCustomAction(name: "Copy visible text") { [weak self] _ in
                self?.accessibilityCopy { rows, _ in SelectionRules.visibleText(rows: rows) } ?? false
            },
            UIAccessibilityCustomAction(name: "Copy last line") { [weak self] _ in
                self?.accessibilityCopy { rows, cursorRow in SelectionRules.lastLine(rows: rows, cursorRow: cursorRow) }
                    ?? false
            },
        ]
    }

    private func accessibilityCopy(_ text: ([TerminalTextRow], _ cursorRow: Int?) -> String?) -> Bool {
        guard let engine = pump?.engine else { return false }
        let rows = engine.text(inViewportRows: 0..<max(0, engine.size.rows))
        // The cursor belongs to the live screen; scrolled back there is none on screen.
        let cursorRow = engine.scrollbar.isAtBottom ? engine.cursorPosition.row : nil
        guard let text = text(rows, cursorRow), !text.isEmpty else {
            showToast("Nothing to copy.")
            return false
        }
        UIPasteboard.general.string = text
        showToast(SelectionRules.copiedToast(text))
        return true
    }
}

// UIKit does not mark the delegate as main-actor; it is called on the main thread.
extension TerminalView: @preconcurrency UIEditMenuInteractionDelegate {
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        // Only our own actions: the system's suggestions (Paste, Look Up, …) are for text
        // views. Paste lives on the key bar.
        var actions: [UIMenuElement] = [
            UIAction(title: "Copy") { [weak self] _ in self?.copySelection() }
        ]
        if let text = pump?.engine.selectedText(),
            let link = SelectionRules.openableLink(in: text, mode: selectionLinkOpenMode)
        {
            actions.append(
                UIAction(title: "Open link") { [weak self] _ in
                    self?.endSelection()
                    self?.onOpenSelectedLink?(link)
                })
        }
        actions.append(UIAction(title: "Select line") { [weak self] _ in self?.selectLineOfSelection() })
        actions.append(UIAction(title: "Select all on screen") { [weak self] _ in self?.selectVisibleScreen() })
        return UIMenu(children: actions)
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration
    ) -> CGRect {
        guard let shown = selectionState.shown, let rect = selectionLayout.boundingRect(for: shown) else {
            return .null
        }
        return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, willPresentMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        selectionMenuVisible = true
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        selectionMenuVisible = false
    }
}
#endif
