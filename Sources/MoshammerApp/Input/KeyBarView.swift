#if canImport(UIKit)
import SessionKit
import TerminalCore
import UIKit

/// The configurable key bar (PLAN M3), built from the profile's `[[keybars]]`
/// entry via `KeyBarModel`.
///
/// - **Always visible.** The bar is not an `inputAccessoryView`: it is a
///   normal view that the terminal's view controller pins to the top of the
///   keyboard layout guide, so the same bar sits on the keyboard when it is
///   up and above the home indicator when it is down (ADR 0009).
/// - **One page at a time.** Buttons are as wide as their labels; a page
///   whose buttons do not fit scrolls sideways. Pages are switched with the
///   page button at the right edge, never by swiping, so a horizontal drag
///   always means "scroll this page".
/// - **Keys fire on release** (touch up inside). The page scrolls, and a
///   scroll view has to see whether a touch becomes a drag before the key
///   may fire; firing on touch down would type a key at the start of every
///   scroll. Keys that repeat start repeating after `repeatDelay` while held.
/// - Every key is a `TerminalAction` handed to `onAction`, which runs it
///   through the terminal's single `InputController`.
/// - **Arrow pad.** A button with the `"dpad"` action sends nothing itself: a
///   tap shows or hides an `ArrowPadView` with the four arrow keys, floating
///   above the bar over the button. The pad is a subview of `padHost` (the
///   terminal view controller's view), not of the scrolling strip, and is tied
///   to the bar's top edge by a constraint, so it follows the keyboard and
///   rotation. It stays open until the button is tapped again, the page or
///   the bar's content changes, or `closeArrowPad()` is called. Its keys fire
///   on touch **down** (nothing scrolls there) and repeat while held; they
///   are ordinary key items and go through `onAction` like every bar key.
///   Press-and-slide: a finger that goes down on the button and moves up
///   opens the pad at once; lifting it over an arrow sends that arrow once
///   and closes the pad. A sideways drag still scrolls the page.
///
/// ## Accessibility (PLAN M10)
/// Every key is a button with a spoken name that comes from its action
/// (`SessionKit.KeyBarAccessibility`: "Escape", "Control, sticky modifier",
/// "Types /clear and presses Enter"), not from its glyph. Sticky modifiers and
/// the mic key report their state as the value, and a change is announced.
/// The bar is one container named "Key bar"; the page button says which page
/// is showing. VoiceOver activates a key through the same touch-up path as a
/// tap, so nothing here is VoiceOver-only.
///
/// Sizes are fixed (15 pt labels, 40 pt high keys, 32 pt minimum width) rather
/// than following Dynamic Type: the bar has one row, and at the largest text
/// sizes two or three keys would fill it, which would take away what the bar
/// is for. The narrowest keys are below the 44 pt touch-target guidance, as
/// the keys of the system keyboard are; the sizes are unchanged from M3. The
/// Large Content Viewer (long press shows the key enlarged) is not installed:
/// its long-press recogniser would compete with key repeat and page scrolling
/// and cannot be tried without a device.
@MainActor
final class KeyBarView: UIView {
    /// Height of the button row: 48 pt, or 44 pt where height is scarce (landscape).
    static func contentHeight(compact: Bool) -> CGFloat { compact ? 44 : 48 }

    /// Held this long, a repeating key starts to repeat…
    static let repeatDelay: TimeInterval = 0.4
    /// …at this interval.
    static let repeatInterval: TimeInterval = 0.06
    /// Width of the two fixed buttons (page, keyboard).
    private static let fixedButtonWidth: CGFloat = 36
    private static let edgeInset: CGFloat = 4

    var onAction: ((TerminalAction) -> Void)?
    var onToggleKeyboard: (() -> Void)?
    /// `voice.activation = "push_to_talk"`: the mic key is held to talk. Its touch is then
    /// read by `SessionKit.VoiceHoldGesture` and reported through `onMicHold`; `onAction`
    /// is not called for it. With VoiceOver running the key stays a toggle.
    var pushToTalk = false {
        didSet {
            guard pushToTalk != oldValue else { return }
            for entry in buttons where entry.item.action == .voice {
                entry.button.accessibilityHint = KeyBarAccessibility.micHint(pushToTalk: pushToTalk)
            }
        }
    }
    var onMicHold: ((VoiceHoldGesture.Output) -> Void)?
    /// Where the arrow pad is shown: an ancestor of the bar that also covers the terminal.
    /// Without one (the settings preview) the arrow pad button does nothing.
    weak var padHost: UIView?
    /// `app.keybar_haptics`: a light tap for every key press.
    var hapticsEnabled = true

    /// The button row occupies the top `contentHeight` points; the rest of the
    /// view is background that reaches down behind the home indicator.
    var contentHeight: CGFloat = KeyBarView.contentHeight(compact: false) {
        didSet { if contentHeight != oldValue { setNeedsLayout() } }
    }

    private var model = KeyBarModel()
    private var pager = KeyBarPager(pageCount: 0)
    private var modifierState = StickyModifierState.allOff
    /// "DE" / "EN" on buttons with the `voice_language_toggle` action (PLAN M8).
    private var voiceLanguageLabel: String?
    /// A dictation is running: the `voice` button is highlighted.
    private var voiceActive = false
    private let rules = KeyBarLayout()
    private let padRules = ArrowPadLayout()

    private let scrollView = KeyBarScrollView()
    private var buttons: [(button: KeyButton, item: KeyBarItem, labelWidth: Double)] = []
    private let pageButton = KeyButton()
    private let keyboardButton = KeyButton()
    private let hairline = UIView()

    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private var repeatTimer: Timer?
    private var didRepeat = false

    /// The open arrow pad, the index (in `buttons`) of the button it belongs to, and the
    /// constraints that place it.
    private var pad: ArrowPadView?
    private var padAnchor: Int?
    private var padLeading: NSLayoutConstraint?
    private var padWidth: NSLayoutConstraint?
    private var padHeight: NSLayoutConstraint?
    /// A touch that went down on an arrow pad button: where (window coordinates), and
    /// whether it has become a slide onto the pad.
    private var slide: (start: CGPoint, active: Bool)?

    /// Push-to-talk: the mic key's touch, the timer for its hold delay, and whether the
    /// touch that is (or was last) down on the mic key is handled as push-to-talk.
    private var micGesture = VoiceHoldGesture()
    private var micTimer: Timer?
    private var micTouchIsHold = false

    init() {
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .dark
        backgroundColor = UIColor(white: 0.11, alpha: 1)

        hairline.backgroundColor = UIColor(white: 1, alpha: 0.12)
        addSubview(hairline)
        addSubview(scrollView)
        scrollView.delegate = self

        accessibilityContainerType = .semanticGroup
        accessibilityLabel = "Key bar"

        pageButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        pageButton.accessibilityLabel = "Next key page"
        pageButton.accessibilityHint = "Shows the next page of keys"
        pageButton.addAction(UIAction { [weak self] _ in self?.showNextPage() }, for: .touchUpInside)
        addSubview(pageButton)

        keyboardButton.addAction(
            UIAction { [weak self] _ in
                self?.tick()
                self?.onToggleKeyboard?()
            }, for: .touchUpInside)
        addSubview(keyboardButton)
        setKeyboardVisible(false)
        rebuildPage()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Content

    /// Shows a profile's key bar. The current page is kept when it still exists.
    func configure(_ model: KeyBarModel) {
        guard model != self.model else { return }
        self.model = model
        pager.setPageCount(model.pages.count)
        rebuildPage()
    }

    /// Shows the sticky modifier phases: off, armed (one-shot), locked.
    func update(_ state: StickyModifierState) {
        let old = modifierState
        modifierState = state
        for entry in buttons {
            guard let modifier = entry.item.modifier else { continue }
            entry.button.phase = state[modifier]
            entry.button.accessibilityValue = KeyBarAccessibility.value(for: state[modifier])
        }
        // A one-shot modifier turns itself off after the next key: say so, the user
        // cannot see the highlight go.
        guard UIAccessibility.isVoiceOverRunning else { return }
        for key in StickyModifierKey.allCases where old[key] != state[key] {
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(KeyBarAccessibility.modifierName(key)) \(KeyBarAccessibility.value(for: state[key]))")
        }
    }

    /// Voice input state (PLAN M8): the label of the language toggle (`nil` = the
    /// configured label) and whether a dictation is running.
    func setVoice(languageLabel: String?, active: Bool) {
        if languageLabel != voiceLanguageLabel {
            voiceLanguageLabel = languageLabel
            voiceActive = active
            // The label's width changes: lay the page out again, keeping its scroll position.
            let offset = scrollView.contentOffset
            rebuildPage(keepingPad: true)
            scrollView.contentOffset = offset
        } else if active != voiceActive {
            voiceActive = active
            for entry in buttons where entry.item.action == .voice { applyVoiceState(to: entry.button) }
        }
    }

    private func applyVoiceState(to button: KeyButton) {
        button.phase = voiceActive ? .armed : .off
        button.accessibilityValue = voiceActive ? "listening" : nil
    }

    /// The keyboard button shows what a tap will do.
    func setKeyboardVisible(_ visible: Bool) {
        let name = visible ? "keyboard.chevron.compact.down" : "keyboard"
        keyboardButton.setSymbol(name, fallbackTitle: visible ? "▾" : "⌨")
        keyboardButton.accessibilityLabel = visible ? "Hide keyboard" : "Show keyboard"
        keyboardButton.accessibilityValue = nil
    }

    private func tick() {
        if hapticsEnabled { haptic.impactOccurred() }
    }

    private func showNextPage() {
        tick()
        pager.next()
        rebuildPage()
        // The keys under the VoiceOver cursor are new ones.
        if UIAccessibility.isVoiceOverRunning {
            let name = model.pages.indices.contains(pager.index) ? model.pages[pager.index].name : nil
            let page = KeyBarAccessibility.pageButton(index: pager.index, count: pager.pageCount).value
            UIAccessibility.post(notification: .layoutChanged, argument: pageButton)
            UIAccessibility.post(notification: .announcement, argument: name.map { "\(page), \($0)" } ?? page)
        }
    }

    /// - Parameter keepingPad: the same page is built again (a label changed): an open arrow
    ///   pad stays open. Otherwise the pad closes with the page it belonged to.
    private func rebuildPage(keepingPad: Bool = false) {
        stopRepeat()
        slide = nil
        scrollView.verticalSlideCandidate = false
        if !keepingPad { closeArrowPad() }
        for entry in buttons { entry.button.removeFromSuperview() }
        buttons = []
        let items = model.pages.indices.contains(pager.index) ? model.pages[pager.index].items : []
        for (index, item) in items.enumerated() {
            let button = KeyButton()
            if item.isArrowPad {
                let labelWidth = button.setContent(label: item.label, symbol: item.symbol)
                configureArrowPadButton(button, at: index)
                scrollView.addSubview(button)
                buttons.append((button, item, labelWidth))
                continue
            }
            let labelWidth: Double
            if item.action == .voiceLanguageToggle, let language = voiceLanguageLabel {
                // The current language instead of the configured label or symbol.
                labelWidth = button.setContent(label: language, symbol: nil)
            } else {
                labelWidth = button.setContent(label: item.label, symbol: item.symbol)
            }
            // The spoken name comes from the action, not from the glyph on the key.
            let spoken = KeyBarAccessibility.describe(item)
            button.accessibilityLabel = spoken.label
            button.accessibilityHint = spoken.hint
            if item.repeats { button.accessibilityHint = "Repeats while held" }
            if let modifier = item.modifier {
                button.phase = modifierState[modifier]
                button.accessibilityValue = KeyBarAccessibility.value(for: modifierState[modifier])
            }
            if item.action == .voiceLanguageToggle, let language = voiceLanguageLabel {
                button.accessibilityValue = language
            }
            if item.action == .voice {
                applyVoiceState(to: button)
                button.accessibilityHint = KeyBarAccessibility.micHint(pushToTalk: pushToTalk)
                button.onTouch = { [weak self] phase, touch in self?.micTouch(phase, touch) }
                // Assistive technologies activate without a hold: always the toggle.
                button.onAccessibilityActivate = { [weak self] in
                    self?.tick()
                    self?.onAction?(.voice)
                }
            }
            button.addAction(UIAction { [weak self] _ in self?.pressBegan(item) }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.pressEnded(item, inside: true) }, for: .touchUpInside)
            button.addAction(
                UIAction { [weak self] _ in self?.pressEnded(item, inside: false) },
                for: [.touchUpOutside, .touchCancel])
            scrollView.addSubview(button)
            buttons.append((button, item, labelWidth))
        }
        pageButton.isHidden = !pager.showsPageButton
        pageButton.setTitle(pager.pageLabel, for: .normal)
        pageButton.accessibilityValue = KeyBarAccessibility.pageButton(index: pager.index, count: pager.pageCount).value
        scrollView.contentOffset = .zero
        if let anchor = padAnchor {
            if buttons.indices.contains(anchor), buttons[anchor].item.isArrowPad {
                showPadState(true, on: buttons[anchor].button)
            } else {
                closeArrowPad()
            }
        }
        setNeedsLayout()
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let insets = safeAreaInsets
        let left = insets.left + Self.edgeInset
        var right = bounds.width - insets.right - Self.edgeInset
        let padding: CGFloat = contentHeight >= 48 ? 4 : 3
        let buttonHeight = contentHeight - 2 * padding
        let spacing = CGFloat(rules.spacing)

        hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1 / max(1, traitCollection.displayScale))

        keyboardButton.frame = CGRect(
            x: right - Self.fixedButtonWidth, y: padding, width: Self.fixedButtonWidth, height: buttonHeight)
        right = keyboardButton.frame.minX - spacing
        if !pageButton.isHidden {
            pageButton.frame = CGRect(
                x: right - Self.fixedButtonWidth, y: padding, width: Self.fixedButtonWidth, height: buttonHeight)
            right = pageButton.frame.minX - spacing
        }

        let width = max(0, right - left)
        scrollView.frame = CGRect(x: left, y: 0, width: width, height: contentHeight)
        let result = rules.layout(labelWidths: buttons.map(\.labelWidth), available: Double(width))
        for (index, entry) in buttons.enumerated() {
            entry.button.frame = CGRect(
                x: CGFloat(result.origins[index]), y: padding, width: CGFloat(result.widths[index]),
                height: buttonHeight)
        }
        scrollView.contentSize = CGSize(width: CGFloat(result.contentWidth), height: contentHeight)
        scrollView.isScrollEnabled = result.scrolls
        positionPad()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { closeArrowPad() }
    }

    override var isHidden: Bool {
        didSet { if isHidden { closeArrowPad() } }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    // MARK: Presses

    private func pressBegan(_ item: KeyBarItem) {
        stopRepeat()
        haptic.prepare()
        guard item.repeats, item.action != nil else { return }
        let timer = Timer(
            fire: Date(timeIntervalSinceNow: Self.repeatDelay), interval: Self.repeatInterval, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatFired(item) }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    private func repeatFired(_ item: KeyBarItem) {
        if !didRepeat {
            didRepeat = true
            // The key is clearly held on purpose: a drifting finger must not
            // turn into a scroll and cut the repeat short.
            scrollView.panGestureRecognizer.isEnabled = false
            tick()
        }
        if let action = item.action { onAction?(action) }
    }

    private func pressEnded(_ item: KeyBarItem, inside: Bool) {
        let repeated = didRepeat
        stopRepeat()
        guard inside, !repeated, let action = item.action else { return }
        // Push-to-talk: the mic key's touch was read by `micTouch`.
        if action == .voice, micTouchIsHold { return }
        tick()
        onAction?(action)
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        didRepeat = false
        scrollView.panGestureRecognizer.isEnabled = true
    }

    // MARK: Push-to-talk

    /// A touch on the mic key. In toggle mode nothing happens here (the key fires on touch
    /// up like every key). In push-to-talk mode the touch goes through `VoiceHoldGesture`:
    /// a short rest starts the dictation, a sideways drag is still the strip's scroll.
    private func micTouch(_ phase: KeyButton.TouchPhase, _ touch: UITouch?) {
        if phase == .began {
            micTouchIsHold = pushToTalk && onMicHold != nil && !UIAccessibility.isVoiceOverRunning
        }
        guard micTouchIsHold else { return }
        switch phase {
        case .began, .moved:
            guard let touch else { return }
            // Window coordinates: the strip may move under the finger before the hold begins.
            let point = touch.location(in: nil)
            let x = Double(point.x)
            let y = Double(point.y)
            feedMicGesture(phase == .began ? .down(x: x, y: y, time: touch.timestamp) : .moved(x: x, y: y, time: touch.timestamp))
        case .ended:
            feedMicGesture(.up(time: touch?.timestamp ?? ProcessInfo.processInfo.systemUptime))
        case .cancelled:
            feedMicGesture(.cancelled)
        }
    }

    private func feedMicGesture(_ input: VoiceHoldGesture.Input) {
        let outputs = micGesture.handle(input)
        micTimer?.invalidate()
        micTimer = nil
        if let deadline = micGesture.deadline {
            // `UITouch.timestamp` counts in system uptime, and so does the deadline.
            let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Never earlier than the deadline, or the gesture would wait for a tick
                    // that does not come again.
                    self?.feedMicGesture(.tick(time: max(deadline, ProcessInfo.processInfo.systemUptime)))
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            micTimer = timer
        }
        for output in outputs {
            switch output {
            case .began:
                // The touch is the mic key's from here on: a drifting finger must not start
                // a scroll, which would cancel the touch and with it the dictation.
                scrollView.panGestureRecognizer.isEnabled = false
            case .released, .cancelled, .lost:
                scrollView.panGestureRecognizer.isEnabled = true
            case .touched, .abandoned, .tapped, .cancelArmed:
                break
            }
            onMicHold?(output)
        }
    }

    // MARK: Arrow pad

    /// Hides the arrow pad, if it is showing. The view controller calls this when the session
    /// on screen changes and when the terminal goes away.
    func closeArrowPad() {
        guard let pad else { return }
        stopRepeat()
        pad.removeFromSuperview()
        self.pad = nil
        padLeading = nil
        padWidth = nil
        padHeight = nil
        if let anchor = padAnchor, buttons.indices.contains(anchor) {
            showPadState(false, on: buttons[anchor].button)
        }
        padAnchor = nil
        if slide?.active == true { slide = nil }
    }

    private func configureArrowPadButton(_ button: KeyButton, at index: Int) {
        let spoken = KeyBarAccessibility.arrowPadButton
        button.accessibilityLabel = spoken.label
        button.accessibilityHint = spoken.hint
        showPadState(false, on: button)
        // Not the touch-up events of the other keys: this button also has to follow the
        // finger when it slides up onto the pad.
        button.onTouch = { [weak self, weak button] phase, touch in
            guard let self, let button else { return }
            self.arrowPadButtonTouch(phase, touch, button: button, index: index)
        }
        button.onAccessibilityActivate = { [weak self] in
            self?.tick()
            self?.toggleArrowPad(at: index)
        }
    }

    /// Tinted while its pad is open, with the state as the accessibility value.
    private func showPadState(_ shown: Bool, on button: KeyButton) {
        button.phase = shown ? .armed : .off
        button.accessibilityValue = KeyBarAccessibility.arrowPadValue(shown: shown)
    }

    private func toggleArrowPad(at index: Int) {
        let wasOpenHere = padAnchor == index
        closeArrowPad()
        if !wasOpenHere { openArrowPad(at: index) }
        if UIAccessibility.isVoiceOverRunning, wasOpenHere || pad != nil {
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(KeyBarAccessibility.arrowPadButton.label) \(KeyBarAccessibility.arrowPadValue(shown: pad != nil))")
        }
    }

    private func openArrowPad(at index: Int) {
        closeArrowPad()
        guard let host = padHost, isDescendant(of: host), buttons.indices.contains(index),
            buttons[index].item.isArrowPad
        else { return }
        let items = buttons[index].item.padKeys
        let pad = ArrowPadView(items: items)
        for (button, item) in zip(pad.buttons, items) {
            // Touch down: nothing scrolls on the pad, so a key need not wait for the release.
            button.addAction(UIAction { [weak self] _ in self?.padPressBegan(item) }, for: .touchDown)
            button.addAction(
                UIAction { [weak self] _ in self?.stopRepeat() }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        }
        pad.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(pad)
        let leading = pad.leadingAnchor.constraint(equalTo: host.leadingAnchor)
        let width = pad.widthAnchor.constraint(equalToConstant: 0)
        let height = pad.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            leading, width, height,
            // Tied to the bar: the pad rides along when the keyboard moves the bar.
            pad.bottomAnchor.constraint(equalTo: topAnchor, constant: -CGFloat(padRules.gap)),
        ])
        self.pad = pad
        padAnchor = index
        padLeading = leading
        padWidth = width
        padHeight = height
        showPadState(true, on: buttons[index].button)
        positionPad()
        if !UIAccessibility.isReduceMotionEnabled {
            pad.alpha = 0
            UIView.animate(withDuration: 0.12) { pad.alpha = 1 }
        }
    }

    /// Chooses the pad's shape for the room above the bar and puts it over its button,
    /// kept inside the host's side insets.
    private func positionPad() {
        guard let pad, let host = padHost, let anchor = padAnchor, buttons.indices.contains(anchor) else { return }
        let button = buttons[anchor].button
        let barTop = convert(CGPoint.zero, to: host).y
        let arrangement = padRules.arrangement(availableHeight: Double(barTop - host.safeAreaInsets.top))
        let result = padRules.layout(arrangement)
        pad.apply(result)
        // A button scrolled out of sight still anchors the pad at the strip's nearer end.
        let strip = scrollView.convert(scrollView.bounds, to: host)
        let buttonMidX = button.convert(button.bounds, to: host).midX
        let anchorMidX = min(max(buttonMidX, strip.minX), strip.maxX)
        let x = padRules.originX(
            anchorMidX: Double(anchorMidX), padWidth: result.width, minX: Double(host.safeAreaInsets.left),
            maxX: Double(host.bounds.width - host.safeAreaInsets.right))
        padLeading?.constant = CGFloat(x)
        padWidth?.constant = CGFloat(result.width)
        padHeight?.constant = CGFloat(result.height)
    }

    /// A key of the pad went down: it fires now and repeats while held.
    private func padPressBegan(_ item: KeyBarItem) {
        guard let action = item.action else { return }
        pressBegan(item)
        tick()
        onAction?(action)
    }

    private func arrowPadButtonTouch(_ phase: KeyButton.TouchPhase, _ touch: UITouch?, button: KeyButton, index: Int) {
        // A button of a page that has been rebuilt meanwhile has nothing to say any more.
        guard buttons.indices.contains(index), buttons[index].button === button else { return }
        switch phase {
        case .began:
            stopRepeat()
            haptic.prepare()
            slide = touch.map { (start: $0.location(in: nil), active: false) }
            // An upward drag from this button is ours, not the page's scroll.
            scrollView.verticalSlideCandidate = padHost != nil
        case .moved:
            guard var current = slide, let touch else { return }
            if !current.active {
                let point = touch.location(in: nil)
                guard padHost != nil,
                    ArrowPadLayout.isSlideUp(dx: Double(point.x - current.start.x), dy: Double(point.y - current.start.y))
                else { return }
                if padAnchor != index { openArrowPad(at: index) }
                guard pad != nil else { return }
                current.active = true
                slide = current
            }
            pad?.highlight(padKey(under: touch))
        case .ended:
            scrollView.verticalSlideCandidate = false
            let finished = slide
            slide = nil
            guard let touch else { return }
            if finished?.active == true {
                pad?.highlight(nil)
                // Lifted over an arrow: that arrow, once, and the pad goes away again. Lifted
                // beside the keys: nothing is sent and the pad stays for taps.
                guard let key = padKey(under: touch), buttons.indices.contains(index),
                    let action = buttons[index].item.padKeys[key.rawValue].action
                else { return }
                tick()
                onAction?(action)
                closeArrowPad()
            } else if button.bounds.insetBy(dx: -20, dy: -20).contains(touch.location(in: button)) {
                tick()
                toggleArrowPad(at: index)
            }
        case .cancelled:
            // The page started to scroll, or the system took the touch.
            scrollView.verticalSlideCandidate = false
            slide = nil
            pad?.highlight(nil)
        }
    }

    private func padKey(under touch: UITouch) -> ArrowPadKey? {
        guard let pad else { return nil }
        let point = touch.location(in: pad)
        return padRules.key(atX: Double(point.x), y: Double(point.y), in: pad.result)
    }
}

extension KeyBarView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The pad stays over its button while the page scrolls under it.
        positionPad()
    }
}

/// The arrow pad: four keys on an opaque backing, floating above the key bar
/// (geometry: `SessionKit.ArrowPadLayout`). It takes touches only on its
/// backing; everything around it, the free corners beside ↑ included, belongs
/// to the terminal underneath.
@MainActor
final class ArrowPadView: UIView {
    /// In the order of `ArrowPadKey.allCases`.
    let buttons: [KeyButton]
    private(set) var result = ArrowPadLayout().layout(.invertedT)
    private let backing = CAShapeLayer()

    init(items: [KeyBarItem]) {
        buttons = items.map { item in
            let button = KeyButton()
            button.setContent(label: item.label, symbol: item.symbol)
            let spoken = KeyBarAccessibility.describe(item)
            button.accessibilityLabel = spoken.label
            button.accessibilityHint = item.repeats ? "Repeats while held" : spoken.hint
            return button
        }
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .dark
        backgroundColor = .clear
        // The bar's colour, a little lighter, so the pad reads as part of the bar on a dark terminal.
        backing.fillColor = UIColor(white: 0.16, alpha: 1).cgColor
        backing.shadowColor = UIColor.black.cgColor
        backing.shadowOpacity = 0.45
        backing.shadowRadius = 6
        backing.shadowOffset = CGSize(width: 0, height: 2)
        layer.addSublayer(backing)
        for button in buttons { addSubview(button) }
        accessibilityContainerType = .semanticGroup
        accessibilityLabel = "Arrow keys"
        apply(result)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func apply(_ result: ArrowPadLayout.Result) {
        self.result = result
        for (button, frame) in zip(buttons, result.keys) { button.frame = Self.rect(frame) }
        let path = UIBezierPath()
        for panel in result.panels { path.append(UIBezierPath(roundedRect: Self.rect(panel), cornerRadius: 10)) }
        // Overlapping rectangles: non-zero winding fills their union.
        backing.fillRule = .nonZero
        backing.path = path.cgPath
        backing.shadowPath = path.cgPath
    }

    /// Shows which key a sliding finger is on (the touch belongs to the bar's button, so the
    /// keys do not highlight by themselves).
    func highlight(_ key: ArrowPadKey?) {
        for (index, button) in buttons.enumerated() { button.isHighlighted = index == key?.rawValue }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        result.contains(x: Double(point.x), y: Double(point.y))
    }

    private static func rect(_ rect: PadRect) -> CGRect {
        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}

/// The scrolling part of a key bar page. Keys highlight at once, and a drag
/// that starts on a key still scrolls (the key's touch is cancelled).
private final class KeyBarScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        scrollsToTop = false
        delaysContentTouches = false
        canCancelContentTouches = true
        contentInsetAdjustmentBehavior = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// By default a scroll view never takes a touch away from a `UIControl`.
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    /// The touch that is down began on an arrow pad button. An upward drag from there slides
    /// onto the pad, so the scroll must not claim it (and cancel the button's touch). The page
    /// only scrolls sideways, so nothing is lost; a sideways drag scrolls as always.
    var verticalSlideCandidate = false

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if verticalSlideCandidate, gestureRecognizer === panGestureRecognizer {
            let velocity = panGestureRecognizer.velocity(in: self)
            if velocity.y < 0, -velocity.y > abs(velocity.x) { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

/// One key of the key bar.
@MainActor
final class KeyButton: UIButton {
    static let labelFont = UIFont.systemFont(ofSize: 15, weight: .medium)
    private static let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)

    /// Sticky modifier keys: off, armed (one-shot) or locked.
    var phase = StickyModifierPhase.off {
        didSet { if phase != oldValue { applyStyle() } }
    }

    enum TouchPhase {
        case began, moved, ended, cancelled
    }

    /// The raw course of a touch on the key, for the arrow pad button, which follows the
    /// finger beyond its own bounds. The touch is `nil` when UIKit has none to give.
    var onTouch: ((TouchPhase, UITouch?) -> Void)?
    /// Replaces the simulated tap of an accessibility activation (VoiceOver double tap,
    /// Switch Control, Voice Control) for keys that work through `onTouch`.
    var onAccessibilityActivate: (() -> Void)?

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let tracking = super.beginTracking(touch, with: event)
        onTouch?(.began, touch)
        return tracking
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let tracking = super.continueTracking(touch, with: event)
        onTouch?(.moved, touch)
        return tracking
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        onTouch?(touch == nil ? .cancelled : .ended, touch)
    }

    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        onTouch?(.cancelled, nil)
    }

    override func accessibilityActivate() -> Bool {
        guard let onAccessibilityActivate else { return super.accessibilityActivate() }
        onAccessibilityActivate()
        return true
    }

    init() {
        super.init(frame: .zero)
        titleLabel?.font = Self.labelFont
        titleLabel?.lineBreakMode = .byClipping
        tintColor = .label
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        isExclusiveTouch = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Shows the SF Symbol if the device has it, otherwise the label.
    /// Returns the width of what is shown, for the layout.
    @discardableResult
    func setContent(label: String, symbol: String?) -> Double {
        if let symbol, let image = UIImage(systemName: symbol, withConfiguration: Self.symbolConfiguration) {
            setTitle(nil, for: .normal)
            setImage(image, for: .normal)
            return Double(image.size.width)
        }
        setImage(nil, for: .normal)
        setTitle(label, for: .normal)
        return Double((label as NSString).size(withAttributes: [.font: Self.labelFont]).width)
    }

    func setSymbol(_ name: String, fallbackTitle: String) {
        setContent(label: fallbackTitle, symbol: name)
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.45 : 1 }
    }

    private func applyStyle() {
        switch phase {
        case .off:
            backgroundColor = UIColor(white: 1, alpha: 0.14)
            setTitleColor(.label, for: .normal)
            tintColor = .label
            layer.borderWidth = 0
            accessibilityTraits.remove(.selected)
        case .armed:
            // One-shot: tinted.
            backgroundColor = UIColor.systemBlue.withAlphaComponent(0.45)
            setTitleColor(.label, for: .normal)
            tintColor = .label
            layer.borderWidth = 0
            accessibilityTraits.insert(.selected)
        case .locked:
            // Locked: solid, with a border (a second cue besides the colour). The fill is
            // darker than the system blue so that the white label reaches WCAG AA.
            backgroundColor = .accentFill
            setTitleColor(.white, for: .normal)
            tintColor = .white
            layer.borderWidth = 2
            layer.borderColor = UIColor.white.cgColor
            accessibilityTraits.insert(.selected)
        }
    }
}
#endif
