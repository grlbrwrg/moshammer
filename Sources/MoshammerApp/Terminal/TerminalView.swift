#if canImport(UIKit)
import MoshammerConfig
import QuartzCore
import SessionKit
import TerminalCore
import UIKit

/// The terminal: draws the engine's render state on a display link and is the
/// first responder for keyboard input.
///
/// ## Threads
/// Everything here runs on the main thread. The render state belongs to this
/// view (created and used only here); the engine is fed on the pump's
/// background task and synchronizes internally (see `TerminalEngine`).
///
/// ## Display link
/// The link runs only while there is something to draw. After half a second
/// without changes it pauses and arms the pump's wake latch; the next chunk
/// of output (or local input) resumes it. It is also paused while the view
/// has no window and while the app is in the background.
///
/// ## Files
/// This file holds the state, rendering, layout and the single input path
/// (`withInput`). Extensions: `+Gestures` (touches → `GestureRecognizer` →
/// scroll, swipes, taps), `+Keyboard` (hardware keys, paste), `+Links`
/// (link hit-testing), `+Selection` (text selection and copy, ADR 0016) and
/// `+HUD` (debug HUD, toast, scrolled indicator).
/// Members are internal rather than private only because of that split.
@MainActor
final class TerminalView: UIView, UIKeyInput {
    // MARK: Hooks for the owner

    /// The grid size after a layout change (debounced).
    var onGridSize: ((TerminalSize) -> Void)?
    var onToggleHUD: (() -> Void)?
    /// The sticky modifiers changed (for the key bar's highlights).
    var onModifierState: ((StickyModifierState) -> Void)?
    /// The view became or stopped being the first responder (keyboard up or down).
    var onFocusChanged: ((Bool) -> Void)?
    /// A paste needs the user's consent; call `confirm` to send it.
    var onPasteConfirmation: ((PasteConfirmation, _ confirm: @escaping () -> Void) -> Void)?
    /// A link was tapped or long-pressed.
    var onLink: ((LinkRequest) -> Void)?
    /// A session action from the key bar or a gesture (switch session, open the picker).
    var onSessionEffect: ((InputEffect) -> Void)?
    /// The voice actions from the key bar or a gesture (`.startVoice`, `.toggleVoiceLanguage`).
    var onVoiceEffect: ((InputEffect) -> Void)?
    /// The user sent input to the session (for its "last activity").
    var onUserInput: (() -> Void)?

    // MARK: Rendering state

    let renderer: any TerminalRenderer
    var renderState: (any TerminalRenderState)?
    var pump: TerminalSessionPump?
    var input: InputController?

    private var displayLink: CADisplayLink?
    var idleTicks = 0
    var isIdle = false
    private var isHeld = false
    private var isAppActive = true
    /// The timestamp of the previous display-link tick; 0 after a pause.
    private var lastTickTime: CFTimeInterval = 0
    /// Spaces the frames of remote output (`app.output_fps`).
    private var frameLimiter = OutputFrameLimiter()
    var outputFPS: Int {
        get { frameLimiter.framesPerSecond }
        set { if frameLimiter.framesPerSecond != newValue { frameLimiter.framesPerSecond = newValue } }
    }
    /// Display ticks without changes before the link pauses.
    private static let idleTickLimit = 30

    var fontChoice = TerminalFontChoice.system
    var fontSize: CGFloat = 13
    private var targetGrid: TerminalSize?
    var appliedGrid: TerminalSize?
    private var resizeTask: Task<Void, Never>?

    // MARK: Overlays (TerminalView+HUD)

    let stats = RenderStats()
    let hudLabel = UILabel()
    var hudTimer: Timer?
    let toastLabel = UILabel()
    var toastTask: Task<Void, Never>?
    /// "↓ 42 lines": shown while the local scrollback is scrolled up.
    let scrolledButton = UIButton(type: .custom)
    var scrolledIndicator = ScrollbackIndicator(scrollbar: TerminalScrollbar(totalRows: 0, offset: 0, visibleRows: 0))

    // MARK: Input state

    /// Hardware-keyboard key repeat (TerminalView+Keyboard).
    var repeatTimer: Timer?

    /// The profile's scroll mode, step size and acceleration.
    var scrollConfiguration = ScrollConfiguration() {
        didSet { input?.scrollConfiguration = scrollConfiguration }
    }
    /// Ask before pasting several lines (profile `paste_confirm_multiline`).
    var confirmMultilinePaste = true {
        didSet { input?.confirmMultilinePaste = confirmMultilinePaste }
    }
    /// The profile's gesture map.
    var gestureActions: [TerminalGesture: TerminalAction] = [:] {
        didSet { gestures.doubleTapEnabled = gestureActions[.doubleTap] != nil }
    }

    // MARK: Gesture state (TerminalView+Gestures)

    var touchTracker = TouchTracker()
    /// Taps wait for a second tap only when the gesture map has a double-tap action.
    var gestures = GestureRecognizer(doubleTapEnabled: false)
    var gestureTimer: Timer?
    var momentum = MomentumScroller()
    var momentumLink: CADisplayLink?
    var momentumCell = (column: 0, row: 0)
    let longPressHaptic = UIImpactFeedbackGenerator(style: .medium)
    /// Two-finger pinch → text size (TerminalView+Gestures).
    var pinch = PinchRecognizer()
    var pinchStartSize = 13.0
    /// A pinch changed the text size (already applied to this view), and whether it has ended.
    var onPinchFontSize: ((CGFloat, _ ended: Bool) -> Void)?

    // MARK: Selection (TerminalView+Selection, ADR 0016)

    var selectionState = TerminalSelectionState()
    /// The highlight and the handles, above the renderer's layer.
    let selectionOverlay = SelectionOverlay()
    /// The highlight colour of the session's theme.
    var selectionTint: SelectionTint {
        get { selectionOverlay.tint }
        set { selectionOverlay.tint = newValue }
    }
    /// The edit menu (created on first use) and whether it is up.
    var selectionMenu: UIEditMenuInteraction?
    var selectionMenuVisible = false
    var selectionAutoScrollTimer: Timer?
    /// `app.link_open_mode`, for the menu's "Open link".
    var selectionLinkOpenMode = LinkOpenMode.inApp
    /// "Open link" in the selection's menu.
    var onOpenSelectedLink: ((SelectionRules.OpenableLink) -> Void)?

    // MARK: UITextInputTraits

    // A terminal wants the keyboard to do nothing clever. The keyboard type
    // stays `.default` so that umlauts and other non-ASCII letters can be typed.
    @objc var autocorrectionType = UITextAutocorrectionType.no
    @objc var autocapitalizationType = UITextAutocapitalizationType.none
    @objc var spellCheckingType = UITextSpellCheckingType.no
    @objc var smartQuotesType = UITextSmartQuotesType.no
    @objc var smartDashesType = UITextSmartDashesType.no
    @objc var smartInsertDeleteType = UITextSmartInsertDeleteType.no
    @objc var inlinePredictionType = UITextInlinePredictionType.no
    @objc var keyboardType = UIKeyboardType.default
    @objc var keyboardAppearance = UIKeyboardAppearance.dark
    @objc var returnKeyType = UIReturnKeyType.default
    @objc var enablesReturnKeyAutomatically = false
    @objc var isSecureTextEntry = false
    // MARK: Setup

    override init(frame: CGRect) {
        let scale = max(1, UITraitCollection.current.displayScale)
        renderer = CoreTextRenderer(font: fontChoice, pointSize: fontSize, scale: scale)
        super.init(frame: frame)

        isOpaque = true
        clipsToBounds = true
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(TerminalTheme.background)
        layer.addSublayer(renderer.layer)
        // Above the rows and the cursor, below the HUD, the toast and the scrolled chip.
        layer.addSublayer(selectionOverlay.layer)
        setUpOverlays()

        // One-, two- and more-finger touches are classified by `GestureRecognizer`
        // (TerminalView+Gestures). Only the HUD toggle is a UIKit recogniser: when
        // it fires, UIKit cancels our touches, and three fingers mean nothing to
        // the classifier anyway.
        let hudTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        hudTap.numberOfTouchesRequired = 3
        // Our own taps and swipes must not wait for this recogniser to give up.
        hudTap.delaysTouchesEnded = false
        addGestureRecognizer(hudTap)

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification,
            object: nil)
        center.addObserver(
            self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification,
            object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Stops the display link and timers. Call before the view is discarded;
    /// the link holds only a proxy, so a missed call cannot leak the view.
    func tearDown() {
        displayLink?.invalidate()
        displayLink = nil
        hudTimer?.invalidate()
        hudTimer = nil
        gestureTimer?.invalidate()
        gestureTimer = nil
        stopSelectionAutoScroll()
        stopMomentum(endScroll: false)
        stopKeyRepeat()
        resizeTask?.cancel()
        toastTask?.cancel()
    }

    // MARK: Session

    /// Connects the view to a live session: a fresh render state for its
    /// engine (so the first frame is a full redraw), and input routed to its
    /// pump. `restoring` is the session's input controller from the last time
    /// it was on screen (sticky modifiers and scroll state); without one a new
    /// controller is made.
    func attach(engine: GhosttyTerminalEngine, pump: TerminalSessionPump, restoring saved: InputController? = nil) {
        stopMomentum(endScroll: false)
        cancelGesture()
        // A selection belongs to the engine it was made in (another session, or the
        // connection before a reconnect).
        endSelection()
        self.pump?.wakeLatch.disarm()
        self.pump = pump
        renderState = try? engine.makeRenderState()
        var controller =
            saved
            ?? InputController(
                encoder: engine, scroll: scrollConfiguration, confirmMultilinePaste: confirmMultilinePaste)
        controller.scrollConfiguration = scrollConfiguration
        controller.confirmMultilinePaste = confirmMultilinePaste
        input = controller
        onModifierState?(controller.modifierState)
        stats.reset()
        renderer.invalidate()
        if let grid = appliedGrid { resizeSession(to: grid) }
        refreshScrolledIndicator()
        wake()
    }

    /// Disconnects the view from its session. Returns the input controller, for
    /// `attach(restoring:)` when the same connection comes back on screen.
    @discardableResult
    func detach() -> InputController? {
        stopMomentum(endScroll: false)
        cancelGesture()
        endSelection()
        stopKeyRepeat()
        pump?.wakeLatch.disarm()
        let controller = input
        pump = nil
        renderState = nil
        input = nil
        refreshScrolledIndicator()
        updateDisplayLink()
        return controller
    }

    // MARK: Appearance

    func setFont(_ choice: TerminalFontChoice, size: CGFloat) {
        guard choice != fontChoice || size != fontSize else { return }
        fontChoice = choice
        fontSize = size
        reconfigureRenderer()
    }

    private func reconfigureRenderer() {
        let scale = window?.screen.scale ?? max(1, traitCollection.displayScale)
        renderer.configure(font: fontChoice, pointSize: fontSize, scale: scale)
        setNeedsLayout()
        wake()
    }

    // MARK: Layout and resize

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window, window.screen.scale != renderer.metrics.scale {
            reconfigureRenderer()
        }
        if window != nil, displayLink == nil {
            let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
            // ProMotion: ask for 120 Hz. (iPhones also need
            // CADisableMinimumFrameDurationOnPhone in Info.plist.)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        setNeedsLayout()
        wake()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.layer.frame = bounds
        selectionOverlay.layer.frame = bounds
        CATransaction.commit()
        renderer.layout(size: bounds.size)
        refreshSelectionOverlay()
        layoutOverlays()
        scheduleGridUpdate()
    }

    /// Layout changes come in bursts (rotation, keyboard animation). The
    /// first size is applied at once, later ones after a short pause, so the
    /// remote program is not resized several times per transition.
    private func scheduleGridUpdate() {
        // Not before the view is in a window: only then the screen scale, and
        // with it the cell size, is final.
        guard window != nil, bounds.width > 1, bounds.height > 1 else { return }
        let grid = renderer.gridSize(fitting: bounds.size)
        guard grid != targetGrid else { return }
        targetGrid = grid
        resizeTask?.cancel()
        if appliedGrid == nil {
            applyGrid(grid)
        } else {
            resizeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                self?.applyGrid(grid)
            }
        }
    }

    private func applyGrid(_ grid: TerminalSize) {
        guard grid != appliedGrid else { return }
        appliedGrid = grid
        resizeSession(to: grid)
        onGridSize?(grid)
        wake()
    }

    private func resizeSession(to grid: TerminalSize) {
        let metrics = renderer.metrics
        pump?.resize(
            cols: grid.cols, rows: grid.rows, cellWidthPx: metrics.cellWidthPx, cellHeightPx: metrics.cellHeightPx)
    }

    // MARK: Display link

    /// Resumes drawing. Call after anything that may have changed the screen
    /// without going through the transport (input, local scrolling, resize), and with
    /// `local: false` when remote output arrived: only that is held to `app.output_fps`.
    func wake(local: Bool = true) {
        if local { frameLimiter.localInteraction(at: CACurrentMediaTime()) }
        if isIdle || displayLink?.isPaused != false { lastTickTime = 0 }
        isIdle = false
        idleTicks = 0
        updateDisplayLink()
    }

    private func updateDisplayLink() {
        displayLink?.isPaused = !(window != nil && isAppActive && renderState != nil && !isIdle)
    }

    fileprivate func displayLinkFired(_ link: CADisplayLink) {
        // A gap of more than one and a half frame intervals since the last
        // tick means the main thread (our drawing, or Core Animation's commit
        // of it) did not keep up.
        let interval = link.targetTimestamp - link.timestamp
        if lastTickTime > 0, interval > 0 {
            let gap = link.timestamp - lastTickTime
            if gap > interval * 1.5 { stats.recordLateTicks(max(1, Int((gap / interval).rounded()) - 1)) }
        }
        lastTickTime = link.timestamp
        stats.recordTick()

        // Too soon after the last frame of remote output: this tick draws nothing, and is
        // not an idle one either.
        guard frameLimiter.mayDraw(at: link.timestamp) else { return }

        switch renderFrame() {
        case .drew, .held:
            idleTicks = 0
        case .idle:
            idleTicks += 1
            if idleTicks >= Self.idleTickLimit { pauseWhenIdle() }
        }
    }

    private func renderFrame() -> RenderFrameResult.Outcome {
        guard let renderState else { return .idle }
        let start = CACurrentMediaTime()
        let result = renderer.render(renderState)
        switch result.outcome {
        case .drew:
            stats.recordFrame(milliseconds: (CACurrentMediaTime() - start) * 1000, result: result)
            frameLimiter.didDraw(at: lastTickTime > 0 ? lastTickTime : start)
            isHeld = false
            // Output can move the viewport (a cleared scrollback, the alternate screen).
            if !scrolledButton.isHidden { refreshScrolledIndicator() }
            // …and a selection with its text, or end it (resize, screen switch).
            if selectionState.mode == .active { refreshSelectionOverlay() }
        case .held:
            stats.recordHeldTick(startsHold: !isHeld)
            isHeld = true
        case .idle:
            isHeld = false
        }
        return result.outcome
    }

    private func pauseWhenIdle() {
        guard let pump else {
            isIdle = true
            updateDisplayLink()
            return
        }
        pump.wakeLatch.arm()
        // Output may have arrived between the last frame and arming the
        // latch; look once more before sleeping.
        if renderFrame() != .idle {
            pump.wakeLatch.disarm()
            idleTicks = 0
            return
        }
        isIdle = true
        updateDisplayLink()
    }

    @objc private func appDidEnterBackground() {
        stopMomentum(endScroll: true)
        cancelGesture()
        dismissSelectionMenu()
        isAppActive = false
        updateDisplayLink()
    }

    @objc private func appWillEnterForeground() {
        isAppActive = true
        renderer.invalidate()
        wake()
    }

    // MARK: Input

    override var canBecomeFirstResponder: Bool { true }
    /// No three-finger undo/copy/paste gestures over the terminal; the
    /// three-finger tap toggles the HUD.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChanged?(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    /// Shows the keyboard, or hides it (the key bar's keyboard button).
    func toggleKeyboard() {
        if isFirstResponder { resignFirstResponder() } else { becomeFirstResponder() }
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        withInput { $0.insertText(text) }
    }

    func deleteBackward() {
        withInput { $0.deleteBackward() }
    }

    /// A key bar, gesture or hardware-key action. The one way actions reach
    /// the session (CLAUDE.md: no parallel input paths).
    func perform(_ action: TerminalAction) {
        withInput { $0.perform(action, at: CACurrentMediaTime()) }
    }

    /// Runs one `InputController` call and performs its effects.
    ///
    /// - Parameter isScroll: the call is part of a scroll gesture. Everything
    ///   else that sends bytes is user input, which brings a scrolled-up
    ///   viewport back to the live screen first.
    func withInput(isScroll: Bool = false, _ body: (inout InputController) -> [InputEffect]) {
        guard var controller = input, let pump else { return }
        let effects = body(&controller)
        input = controller
        guard !effects.isEmpty else { return }
        // Typing (keyboard, key bar, paste, dictation) goes to the terminal as always and
        // ends a selection; scrolling and sticky-modifier taps do not.
        if !isScroll, isSelecting, ScrollbackIndicator.snapsToBottom(effects) { endSelection() }
        if !isScroll, ScrollbackIndicator.snapsToBottom(effects), !pump.engine.scrollbar.isAtBottom {
            pump.engine.scrollViewportToBottom()
        }
        for effect in pump.perform(effects) { handle(effect) }
        if !isScroll { onUserInput?() }
        refreshScrolledIndicator()
        wake()
    }

    /// The effects the pump leaves to the UI.
    private func handle(_ effect: InputEffect) {
        switch effect {
        case .modifierStateChanged(let state):
            onModifierState?(state)
        case .wheelUnavailable:
            showToast("The remote program does not report the mouse.\nUse ⋯ › Scroll › Local scrollback.")
        case .requestPaste:
            pasteFromClipboard()
        case .switchSession, .openSessionPicker, .openMenu:
            onSessionEffect?(effect)
        case .startVoice, .toggleVoiceLanguage:
            onVoiceEffect?(effect)
        default:
            // `.send`, `.delay` and `.scrollViewport` were performed by the pump.
            break
        }
    }

    /// Turns off the sticky modifiers that lost their key when the key bar or the gesture
    /// map changed under the session; the others keep their state.
    func clearStickyModifiers(except keys: Set<StickyModifierKey>) {
        guard var controller = input else { return }
        let effects = controller.clearModifiers(except: keys)
        input = controller
        for case .modifierStateChanged(let state) in effects { onModifierState?(state) }
    }

    @objc private func handleThreeFingerTap() {
        onToggleHUD?()
    }

    // MARK: Copy from a hardware keyboard (⌘C; see TerminalView+Selection)

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.copy(_:)) {
            return selectionState.mode == .active && selectionState.shown != nil
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        copySelection()
    }

    // MARK: Accessibility (PLAN M10)

    // The terminal is one accessibility element: "Terminal, <session>", with the lines
    // around the cursor as its value (`SessionKit.TerminalAccessibility`). The value is
    // read from the engine only when VoiceOver (or another assistive technology) asks for
    // it, never per frame. It is terminal content: it goes to the accessibility API and
    // nowhere else. Because the view is an element, its overlays are not: the toast is
    // announced (`showToast`), and "jump to the latest output" is a custom action.

    /// The session's name for VoiceOver; set by the view controller.
    var accessibilitySessionName = ""

    override var isAccessibilityElement: Bool {
        get { true }
        set {}
    }

    override var accessibilityLabel: String? {
        get { TerminalAccessibility.label(sessionName: accessibilitySessionName) }
        set {}
    }

    override var accessibilityValue: String? {
        get {
            guard let engine = pump?.engine else { return "No connection" }
            let rows = engine.text(inViewportRows: 0..<max(0, engine.size.rows))
            // The cursor belongs to the live screen; scrolled back, the last lines shown.
            let cursorRow = engine.scrollbar.isAtBottom ? engine.cursorPosition.row : nil
            return TerminalAccessibility.value(rows: rows, cursorRow: cursorRow)
        }
        set {}
    }

    override var accessibilityHint: String? {
        get {
            isFirstResponder
                ? "Type with the keyboard. Swipe up or down with three fingers to scroll back."
                : "Double tap to show the keyboard. Swipe up or down with three fingers to scroll back."
        }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            // Copying without a drag (ADR 0016): the visible text, or the last line.
            var actions = pump == nil ? [] : selectionAccessibilityActions
            if scrolledIndicator.isVisible {
                actions.insert(
                    UIAccessibilityCustomAction(name: "Jump to the latest output") { [weak self] _ in
                        self?.jumpToBottom()
                        return true
                    }, at: 0)
            }
            return actions.isEmpty ? nil : actions
        }
        set {}
    }

    /// VoiceOver's double tap: bring up the keyboard.
    override func accessibilityActivate() -> Bool {
        if !isFirstResponder { becomeFirstResponder() }
        return true
    }

    /// VoiceOver's three-finger swipe: one screen of the local scrollback.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard let engine = pump?.engine else { return false }
        let page = max(1, engine.size.rows - 1)
        let before = engine.scrollbar
        switch direction {
        // Swiping down reveals what is above, as in a scroll view.
        case .down: engine.scrollViewport(byRows: -page)
        case .up: engine.scrollViewport(byRows: page)
        default: return false
        }
        guard engine.scrollbar != before else { return false }
        stopMomentum(endScroll: true)
        refreshScrolledIndicator()
        wake()
        let indicator = ScrollbackIndicator(scrollbar: engine.scrollbar)
        let position =
            indicator.isVisible
            ? (indicator.rowsFromBottom == 1 ? "1 line above the end" : "\(indicator.rowsFromBottom) lines above the end")
            : "Latest output"
        UIAccessibility.post(notification: .pageScrolled, argument: position)
        return true
    }

    // MARK: Touches (see TerminalView+Gestures)

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesChanged(touches, phase: .began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesChanged(touches, phase: .moved)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesChanged(touches, phase: .ended)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesChanged(touches, phase: .cancelled)
    }

    // MARK: Hardware keyboard (see TerminalView+Keyboard)

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = handlePressesBegan(presses)
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        stopKeyRepeat()
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        stopKeyRepeat()
        super.pressesCancelled(presses, with: event)
    }
}

/// The display link retains its target; this proxy breaks the cycle and stops
/// the link when the view is gone.
@MainActor
private final class DisplayLinkProxy: NSObject {
    private weak var view: TerminalView?

    init(_ view: TerminalView) {
        self.view = view
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.displayLinkFired(link)
    }
}

/// Fallback colours when a profile's theme is unusable (themes proper are M9).
enum TerminalTheme {
    static let foreground = TerminalColor(rgb: 0xE6E6E6)
    static let background = TerminalColor(rgb: 0x0C0C10)
}
#endif
