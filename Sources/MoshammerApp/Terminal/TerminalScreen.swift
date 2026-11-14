#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI
import TerminalCore

/// The terminal of the active session with its overlays: the state chip, the status card,
/// the clipboard prompt, the host key and password prompts, and the options menu.
///
/// One `TerminalHost` serves all sessions: switching rebinds its controller instead of
/// building a new one (ADR 0010).
struct TerminalScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var manager: SessionManager
    @ObservedObject var session: SessionModel
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var appearanceShown = false
    /// The theme saved in the appearance sheet; written once the sheet is gone, so that the
    /// save's alerts can appear on this screen.
    @State private var pendingTheme: Theme?
    /// The entry chosen in the menu sheet (`open_menu`); run once the sheet is gone.
    @State private var pendingCommand: TerminalMenuCommand?

    var body: some View {
        if let mismatch = session.transportState.hostKeyMismatch, case .needsUser(.hostKeyMismatch) = session.phase {
            HostKeyMismatchView(mismatch: mismatch, onClose: { manager.close(session.id) })
        } else {
            ZStack(alignment: .top) {
                Color(uiColor: UIColor(session.backgroundColor)).ignoresSafeArea()
                // The controller handles the safe area and the keyboard itself.
                TerminalHost(
                    manager: manager, session: session, showHUD: session.showHUD,
                    scroll: session.scrollConfiguration(for: session.scrollChoice), font: session.font,
                    fontSize: session.fontSize, isConnected: session.phase.isConnected,
                    keybarHaptics: app.configuration.app.keybarHaptics,
                    outputFPS: app.configuration.app.outputFPS
                )
                .ignoresSafeArea()

                if session.isDimmed {
                    // The last screen, not live.
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                SessionStatusOverlay(session: session, onClose: { manager.close(session.id) })

                if let prompt = session.clipboardPrompt {
                    ClipboardPromptView(prompt: prompt) { session.answerClipboardPrompt($0) }
                        .frame(maxHeight: .infinity, alignment: .center)
                }
                if let prompt = session.hostKeyPrompt {
                    HostKeyPromptView(prompt: prompt) { session.answerHostKeyPrompt(trust: $0) }
                }
                if let prompt = session.passwordPrompt {
                    PasswordPromptView(prompt: prompt) { session.answerPasswordPrompt($0, save: $1) }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: session.isDimmed)
            .overlay(alignment: session.input.menuButton.position.alignment ?? .topTrailing) {
                // Hidden only when a key or a gesture opens the menu (`SessionInputPlan.menuButton`).
                if session.hostKeyPrompt == nil, session.passwordPrompt == nil, !session.input.menuButton.isHidden {
                    optionsButton(session.input.menuButton)
                }
            }
            .sheet(isPresented: $manager.pickerShown, onDismiss: { app.walking.showPendingStart() }) {
                SessionPickerView(app: app, manager: manager)
            }
            .background {
                // A second sheet needs its own view to hang on.
                Color.clear
                    .sheet(isPresented: $appearanceShown, onDismiss: savePendingTheme) {
                        NavigationStack {
                            ThemeEditorView(app: app, themeID: session.resolved.theme.id) { theme in
                                pendingTheme = theme
                                appearanceShown = false
                            }
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Close") { appearanceShown = false }
                                }
                            }
                        }
                    }
            }
            .background {
                // The menu as a sheet, for an `open_menu` key or gesture.
                Color.clear
                    .sheet(isPresented: $manager.menuShown, onDismiss: runPendingCommand) {
                        TerminalMenuSheet(entries: menuEntries, perform: performFromSheet)
                    }
            }
            .modifier(ConfigSaveAlerts(app: app))
            .preferredColorScheme(.dark)
            // In landscape the terminal reaches the top edge of the screen, where a scroll
            // drag would pull down Notification Centre: there the first swipe from the edge
            // only shows the system's grabber. In portrait the status bar is in between.
            .defersSystemGestures(on: verticalSizeClass == .compact ? .top : [])
        }
    }

    private func savePendingTheme() {
        guard let theme = pendingTheme else { return }
        pendingTheme = nil
        app.saveTheme(theme)
    }

    // MARK: Options menu (ADR 0018)

    /// What the menu's built-ins need to know about the session on screen.
    private var menuState: TerminalMenuState {
        TerminalMenuState(
            isConnected: session.phase.isConnected,
            runsOverMoshFallback: session.moshFallback != nil,
            otherSessions: manager.sessions.filter { $0.id != session.id }.map { other in
                TerminalMenuState.OtherSession(
                    id: other.id, name: other.displayName, stateLabel: other.stateLabel,
                    hasBadge: manager.entry(other.id)?.hasBadge == true)
            },
            showsHUD: session.showHUD,
            scroll: TerminalMenuScrollOption(rawValue: session.scrollChoice.rawValue) ?? .wheel,
            hasScrollKeys: session.input.keyScrollMode != nil,
            fontSizeLabel: FontSizing.label(Double(session.fontSize)),
            // After a pinch or the text size entries: the size is this session's only.
            themeNameForOwnFontSize: session.hasOwnFontSize ? session.currentTheme(in: app.configuration)?.name : nil,
            keyboardShown: manager.keyboardShownForMenu,
            syncConfigured: app.sync.settings.enabled && app.sync.settings.isConfigured)
    }

    /// The profile's menu for the session's state (`SessionKit.TerminalMenuModel`).
    private var menuEntries: [TerminalMenuEntry] {
        session.input.menu.entries(for: menuState)
    }

    /// The ⋯ button, where the menu puts it. Bottom positions sit above the key bar.
    @ViewBuilder private func optionsButton(_ button: TerminalMenuButton) -> some View {
        TerminalMenuButtonView(
            button: button, entries: menuEntries, hasBadge: manager.hasBackgroundBadge, perform: perform
        )
        .padding(
            .bottom,
            button.position.isBottom ? KeyBarView.contentHeight(compact: verticalSizeClass == .compact) : 0)
    }

    /// A command chosen in the sheet (`open_menu`). Switches and the scroll picker apply at
    /// once and leave the sheet open; everything else runs when the sheet is gone, because
    /// it may show a sheet of its own or needs the terminal back.
    private func performFromSheet(_ command: TerminalMenuCommand) {
        switch command {
        case .selectScroll, .builtin(.debugHUD):
            perform(command)
        default:
            pendingCommand = command
            manager.menuShown = false
        }
    }

    private func runPendingCommand() {
        guard let command = pendingCommand else { return }
        pendingCommand = nil
        perform(command)
    }

    /// Runs a menu entry. Built-ins call the app's own functions; a custom entry goes
    /// through the session's `InputController`, like a key bar button.
    private func perform(_ command: TerminalMenuCommand) {
        switch command {
        case .switchSession(let id):
            manager.activate(id)
        case .selectScroll(let option):
            if let choice = SessionModel.ScrollChoice(rawValue: option.rawValue) { session.scrollChoice = choice }
        case .action(let action):
            manager.terminal?.terminalView.perform(action)
        case .builtin(let builtin):
            performBuiltin(builtin)
        }
    }

    private func performBuiltin(_ builtin: MenuBuiltin) {
        switch builtin {
        case .sessions:
            manager.pickerShown = true
        case .hosts:
            manager.showHome()
        case .selectText:
            // Text selection without a long press (ADR 0016): the next drag selects.
            manager.terminal?.terminalView.armSelection()
        case .debugHUD:
            session.showHUD.toggle()
        case .appearance:
            // The session's theme: font, text size and colours (ADR 0013).
            appearanceShown = true
        case .textLarger:
            session.fontSize = CGFloat(FontSizing.stepped(Double(session.fontSize), by: 1))
        case .textSmaller:
            session.fontSize = CGFloat(FontSizing.stepped(Double(session.fontSize), by: -1))
        case .saveSizeToTheme:
            guard var theme = session.currentTheme(in: app.configuration) else { return }
            theme.fontSize = FontSizing.quantize(Double(session.fontSize))
            app.saveTheme(theme)
        case .reconnect:
            session.retry()
        case .retryMosh:
            // The session runs over the SSH fallback (ADR 0011).
            session.retryMosh()
        case .closeSession:
            manager.close(session.id)
        case .keyboardToggle:
            manager.terminal?.terminalView.toggleKeyboard()
        case .paste:
            manager.terminal?.terminalView.perform(.paste)
        case .configSyncCheck:
            app.sync.check(manual: true)
            manager.toast("Checking the config on the host…\nThe result is under Settings › Config sync.")
        case .sessionList, .scrollMode, .divider:
            // Resolved into session entries, the scroll picker and separators.
            break
        }
    }
}

/// The alerts of a config save (a notice, the "comments will be lost" question). On the
/// home screen and on the terminal screen, because "Always for this host" saves from there.
struct ConfigSaveAlerts: ViewModifier {
    @ObservedObject var app: AppModel

    func body(content: Content) -> some View {
        content
            .alert(
                app.notice?.title ?? "",
                isPresented: Binding(get: { app.notice != nil }, set: { if !$0 { app.notice = nil } }),
                presenting: app.notice
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { notice in
                Text(notice.message)
            }
            .background {
                // A second alert needs its own view to hang on.
                Color.clear
                    .alert("Comments will be lost", isPresented: $app.commentWarningShown) {
                        Button("Save", role: .destructive) { app.confirmPendingSave() }
                        Button("Cancel", role: .cancel) { app.cancelPendingSave() }
                    } message: {
                        Text(
                            "config.toml contains comments. Saving from the app rewrites the file without them. The current file is kept as config.toml.bak."
                        )
                    }
            }
    }
}

/// Hosts the UIKit terminal in SwiftUI, points it at the active session and forwards the
/// options.
private struct TerminalHost: UIViewControllerRepresentable {
    let manager: SessionManager
    let session: SessionModel
    let showHUD: Bool
    let scroll: ScrollConfiguration
    let font: TerminalFontChoice
    let fontSize: CGFloat
    let isConnected: Bool
    /// `app.keybar_haptics`.
    let keybarHaptics: Bool
    /// `app.output_fps`.
    let outputFPS: Int

    func makeUIViewController(context: Context) -> TerminalViewController {
        let controller = TerminalViewController(session: session, manager: manager)
        manager.terminal = controller
        return controller
    }

    func updateUIViewController(_ controller: TerminalViewController, context: Context) {
        controller.bind(session)
        controller.keyBar.hapticsEnabled = keybarHaptics
        controller.terminalView.outputFPS = outputFPS
        controller.apply(
            showHUD: showHUD, scroll: scroll, font: font, fontSize: fontSize, isConnected: isConnected)
    }

    static func dismantleUIViewController(_ controller: TerminalViewController, coordinator: ()) {
        controller.tearDown()
    }
}
#endif
