#if canImport(UIKit)
import SessionKit
import TerminalCore
import UIKit

/// Lays out the terminal and the key bar between the safe area and the
/// keyboard, and connects them to the session model.
///
/// ## Layout (ADR 0009)
/// ```
/// safe area top ─┬───────────────┐
///                │ TerminalView  │   leading/trailing: safe area (notch in landscape)
///                │   ┌─────────┐ │   arrow pad (while open): a subview of this view,
///                │   └─────────┘ │   over the terminal, tied to the bar's top edge
///                ├───────────────┤ ← keyboardLayoutGuide.top − key bar height
///                │ KeyBarView    │   full width; buttons inset by its own safe area
/// keyboardLayoutGuide.top ───────┤
///                │ keyboard, or the home-indicator inset (bar background continues)
/// view bottom ───┴───────────────┘
/// ```
/// `keyboardLayoutGuide.top` is the top of the keyboard while it is up and
/// the bottom safe-area edge while it is down, and UIKit animates it with the
/// keyboard and through rotation. So one bar is always visible, always right
/// under the terminal's last row, with no second copy as an
/// `inputAccessoryView` to keep in sync and nothing to measure by hand.
///
/// ## Sessions (ADR 0010)
/// There is one terminal view and one key bar for all live sessions. `bind`
/// points them at another session: the view detaches from the old session's
/// engine (which keeps being fed off-main) and attaches to the new one with a
/// fresh render state, so the display link only ever draws the session on
/// screen and the first frame after a switch is a full redraw. The view stays
/// first responder throughout, so the keyboard neither drops nor jumps.
final class TerminalViewController: UIViewController {
    private(set) var session: SessionModel
    let manager: SessionManager
    let terminalView = TerminalView()
    let keyBar = KeyBarView()
    /// Voice input (PLAN M8); wired up in `TerminalViewController+Voice`.
    let voice = VoiceInputController()
    private var keyBarTop: NSLayoutConstraint?
    private var reportedConfigIssues: Set<SessionID> = []
    /// Bring the keyboard back when the in-app browser closes.
    var restoreKeyboardAfterBrowser = false

    init(session: SessionModel, manager: SessionManager) {
        self.session = session
        self.manager = manager
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        keyBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(terminalView)
        view.addSubview(keyBar)
        let keyBarTop = keyBar.topAnchor.constraint(
            equalTo: view.keyboardLayoutGuide.topAnchor, constant: -KeyBarView.contentHeight(compact: false))
        self.keyBarTop = keyBarTop
        NSLayoutConstraint.activate([
            terminalView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            terminalView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            terminalView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            terminalView.bottomAnchor.constraint(equalTo: keyBar.topAnchor),
            keyBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyBarTop,
            // Down to the screen edge: behind the keyboard, or behind the home indicator.
            keyBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // The arrow pad floats over the terminal, above the bar.
        keyBar.padHost = view

        connectViews()
        installVoice()
        attachSession()
    }

    /// The hooks that do not depend on which session is shown.
    private func connectViews() {
        keyBar.onAction = { [weak self] action in
            self?.terminalView.perform(action)
        }
        keyBar.onToggleKeyboard = { [weak self] in
            self?.terminalView.toggleKeyboard()
        }
        terminalView.onModifierState = { [weak self] state in
            self?.keyBar.update(state)
        }
        terminalView.onFocusChanged = { [weak self] focused in
            self?.keyBar.setKeyboardVisible(focused)
            // For the menu's keyboard entry. Deferred: the focus can change during a SwiftUI update.
            DispatchQueue.main.async { [weak self] in
                self?.manager.keyboardChanged(shown: focused)
            }
        }
        terminalView.onPasteConfirmation = { [weak self] confirmation, confirm in
            self?.presentPasteConfirmation(confirmation, confirm: confirm)
        }
        terminalView.onLink = { [weak self] request in
            self?.handleLink(request)
        }
        terminalView.onGridSize = { [weak self] size in
            // Sessions connect only now, so the pty request carries the real size.
            // Deferred: this runs inside a layout pass, and starting publishes
            // state that SwiftUI observes.
            DispatchQueue.main.async { [weak self] in
                self?.manager.gridChanged(size)
            }
        }
        terminalView.onToggleHUD = { [weak self] in
            self?.session.showHUD.toggle()
        }
        terminalView.onSessionEffect = { [weak self] effect in
            // Deferred: switching rebinds this view, and we are inside its input path.
            DispatchQueue.main.async { [weak self] in
                self?.manager.handle(effect)
            }
        }
        terminalView.onUserInput = { [weak self] in
            guard let self else { return }
            self.manager.noteInput(self.session.id)
        }
        terminalView.onPinchFontSize = { [weak self] size, ended in
            self?.pinchChangedFontSize(size, ended: ended)
        }
        terminalView.onOpenSelectedLink = { [weak self] link in
            self?.openSelectedLink(link)
        }
    }

    /// Points the terminal view and the key bar at `session`.
    private func attachSession() {
        let background = UIColor(session.backgroundColor)
        view.backgroundColor = background
        terminalView.backgroundColor = background
        // An open arrow pad belongs to the session it was opened in.
        keyBar.closeArrowPad()
        keyBar.configure(session.input.keyBar)
        terminalView.accessibilitySessionName = session.displayName
        applySelectionAppearance()
        refreshVoiceKeys()
        terminalView.gestureActions = session.input.gestures
        terminalView.confirmMultilinePaste = session.input.confirmMultilinePaste
        terminalView.scrollConfiguration = session.scrollConfiguration(for: session.scrollChoice)
        terminalView.setHUDVisible(session.showHUD)
        terminalView.setFont(session.font, size: session.fontSize)

        session.onLiveChanged = { [weak self] live in
            guard let self else { return }
            if let live {
                // A new connection: its engine and input state are new.
                self.terminalView.attach(engine: live.engine, pump: live.pump)
            } else {
                self.terminalView.detach()
            }
        }
        session.onOutputWake = { [weak self] in
            self?.terminalView.wake(local: false)
        }
        session.onToast = { [weak self] text in
            self?.terminalView.showToast(text)
        }
        if let live = session.live {
            terminalView.attach(engine: live.engine, pump: live.pump, restoring: session.savedInput)
            session.savedInput = nil
        } else {
            terminalView.detach()
        }
        reportConfigIssuesOnce()
    }

    /// Lets go of the session on screen, keeping what it needs to come back.
    private func detachSession() {
        let controller = terminalView.detach()
        if session.live != nil { session.savedInput = controller }
        session.onLiveChanged = nil
        session.onOutputWake = nil
        session.onToast = nil
        // Nobody draws it now: the session listens for output itself (activity badge).
        session.armForBackgroundActivity()
    }

    /// Shows another session in this terminal (session switch).
    func bind(_ new: SessionModel) {
        guard new !== session else { return }
        loadViewIfNeeded()
        // A dictation belongs to the session it was started for.
        voice.interrupt(.sessionSwitched)
        detachSession()
        session = new
        attachSession()
    }

    /// The config changed while this session is on screen (ADR 0013, change of 2026-11-11):
    /// the key bar is rebuilt in place and the terminal view takes the new settings. The
    /// session model has them already (`SessionModel.refreshSettings`); `refresh` says what
    /// changed, so nothing else is touched.
    func settingsChanged(_ refresh: SessionSettingsRefresh) {
        guard isViewLoaded else { return }
        let updates = refresh.updates
        if updates.contains(.keyBar) {
            // Keeps the page when it still exists; an open arrow pad closes and a key that
            // is repeating stops (`KeyBarView.configure`).
            keyBar.configure(session.input.keyBar)
        }
        if updates.contains(.gestures) { terminalView.gestureActions = session.input.gestures }
        if updates.contains(.keyBar) || updates.contains(.gestures) {
            // Armed or locked modifiers stay as they are while their key still exists.
            terminalView.clearStickyModifiers(except: refresh.stickyModifiers)
        }
        if updates.contains(.pasteConfirmation) {
            terminalView.confirmMultilinePaste = session.input.confirmMultilinePaste
        }
        if updates.contains(.scroll) {
            terminalView.scrollConfiguration = session.scrollConfiguration(for: session.scrollChoice)
        }
        if updates.contains(.theme) {
            // The model applied the theme to the engine; font and size arrive through `apply`.
            appearanceChanged()
        } else if updates.contains(.linkOpenMode) {
            applySelectionAppearance()
        }
        if updates.contains(.name) { terminalView.accessibilitySessionName = session.displayName }
        if updates.contains(.voice) || updates.contains(.keyBar) { refreshVoiceKeys() }
        // A button or gesture that cannot be used costs that one item, as when a session
        // is opened with it.
        if let summary = refresh.issueSummary { terminalView.showToast(summary) }
    }

    /// Settings that could not be used (a hand-edited file): say so once per session.
    private func reportConfigIssuesOnce() {
        guard viewIfLoaded?.window != nil, !reportedConfigIssues.contains(session.id),
            let summary = session.input.issueSummary
        else { return }
        reportedConfigIssues.insert(session.id)
        terminalView.showToast(summary)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // Landscape on a phone: every point of height counts.
        let height = KeyBarView.contentHeight(compact: traitCollection.verticalSizeClass == .compact)
        if keyBarTop?.constant != -height {
            keyBarTop?.constant = -height
            keyBar.contentHeight = height
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The screen stays on while a terminal is open.
        UIApplication.shared.isIdleTimerDisabled = true
        reportConfigIssuesOnce()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        keyBar.closeArrowPad()
    }

    func apply(
        showHUD: Bool, scroll: ScrollConfiguration, font: TerminalFontChoice, fontSize: CGFloat, isConnected: Bool
    ) {
        loadViewIfNeeded()
        terminalView.setHUDVisible(showHUD)
        if terminalView.scrollConfiguration != scroll { terminalView.scrollConfiguration = scroll }
        terminalView.setFont(font, size: fontSize)
        // Bring the keyboard up when a session becomes usable for the first time. Not on
        // reconnects and not on switches: there the keyboard stays as the user left it.
        // Deferred, because this is called during a SwiftUI update.
        if isConnected, !session.didOfferKeyboard {
            session.didOfferKeyboard = true
            DispatchQueue.main.async { [weak self] in
                _ = self?.terminalView.becomeFirstResponder()
            }
        }
    }

    func tearDown() {
        UIApplication.shared.isIdleTimerDisabled = false
        voice.tearDown()
        _ = terminalView.resignFirstResponder()
        detachSession()
        terminalView.tearDown()
    }
}
#endif
