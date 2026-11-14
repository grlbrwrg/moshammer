#if canImport(UIKit)
import Combine
import Foundation
import KeyStore
import MoshKit
import MoshammerConfig
import SessionKit
import SwiftUI
import TerminalCore
import Transport

/// The live sessions (PLAN M5): opens, switches and closes them, and feeds them the app's
/// lifecycle and the network's changes. The rules are in `SessionKit` (`SessionList`,
/// `ReconnectMachine`, `NetworkPathTracker`, tested on Linux); this class holds the
/// `SessionModel`s and talks to UIKit.
///
/// ## Lifecycle (ADR 0010)
/// - Background: nothing is closed. A short background task lets pending writes go out,
///   the set of sessions is written to `sessions.json`, and every session is told that
///   iOS is about to suspend the app. The connections die silently some time later.
/// - Foreground: every session is asked to come back, the active one first: those that
///   still look connected are probed (one SSH keepalive), and after a pause of 20 s or more a
///   new connection races the probe at once (signed in, its startup command held back until
///   it wins); dead ones reconnect at once and then with backoff, at most four at a time
///   (`ReconnectScheduler`). No attempt started here shows a prompt, so this runs under the
///   lock cover without asking for anything. See ADR 0010, change of 2026-11-11.
/// - Network changes (`NWPathMonitor`, debounced): "no network" pauses retries and shows
///   "Offline"; a usable path after any change probes and reconnects.
/// - If iOS ended the app meanwhile, the next launch opens the sessions of `sessions.json`
///   again.
///
/// ## Mosh sessions (ADR 0011)
/// The same events mean something else for a session that is connected over Mosh, because
/// its remote session survives without the app: on the way to the background its snapshot
/// goes to the Keychain; on return and on a network change its UDP socket is replaced
/// (`rebind`) and the protocol carries on, with no reconnect and no fresh engine; after
/// the app was ended, the next launch resumes the very session from the snapshot that
/// `sessions.json` names. That is `SessionRuntime`'s and `MoshSessionTransport`'s doing;
/// this class only hands the events on.
@MainActor
final class SessionManager: ObservableObject {
    /// In switcher order.
    @Published private(set) var sessions: [SessionModel] = []
    @Published private(set) var activeID: SessionID?
    /// The terminal is on screen (rather than the home screen).
    @Published private(set) var isTerminalShown = false
    /// The session picker sheet over the terminal.
    @Published var pickerShown = false {
        didSet { pickerShownChanged(from: oldValue) }
    }

    /// The terminal's menu as a sheet: an `open_menu` key or gesture (ADR 0018).
    @Published var menuShown = false {
        didSet { menuShownChanged(from: oldValue) }
    }
    /// The on-screen keyboard is up (the terminal view is first responder).
    @Published private(set) var keyboardShown = false

    /// Order, active session, badges and activity times. Changes that the UI shows are
    /// announced with `objectWillChange`; activity times are read when a list is drawn.
    private(set) var list = SessionList()
    /// The terminal screen's controller, while it exists (toasts, keyboard).
    weak var terminal: TerminalViewController?

    /// Not private: voice input reads the profile's current voice settings and saves the
    /// language toggle through it (`TerminalViewController+Voice`).
    unowned let app: AppModel
    private let services: SessionServices
    private let restoreStore: SessionRestoreStore
    private let pathMonitor: any NetworkPathMonitoring
    private var pathTracker = NetworkPathTracker()
    private var pathSettleTask: Task<Void, Never>?
    /// How long the app was suspended (ADR 0010, change of 2026-11-11): marked on the way
    /// to the background and once a second while the app still runs there.
    private var suspension = SuspensionDetector()
    private var suspensionTicker: Task<Void, Never>?
    /// Spreads the reconnects after a wake-up, the session on screen first.
    private let reconnects: ReconnectScheduler
    private var observers: [any NSObjectProtocol] = []
    private var lockObserver: AnyCancellable?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// The terminal view's grid, once one was laid out (or restored).
    private var grid: TerminalSize?
    private var didRestore = false
    private var keyboardWasUpForPicker = false
    private var keyboardWasUpForMenu = false

    init(app: AppModel, supportDirectory: URL, pathMonitor: any NetworkPathMonitoring = SystemPathMonitor()) {
        self.app = app
        // Mosh snapshots hold the session key: Keychain only, readable while the device is
        // unlocked, never synchronized (ADR 0011).
        let snapshots = MoshSnapshotStore(storage: KeychainSecretStorage(service: MoshSnapshotStore.keychainService))
        let transports = SessionTransportRegistry()
        transports.register(MoshSessionTransportProvider(snapshots: snapshots), for: .mosh)
        let reconnects = ReconnectScheduler()
        self.reconnects = reconnects
        services = SessionServices(
            keyStore: app.keyStore, knownHosts: app.knownHosts, passwords: app.passwords, secrets: SessionSecrets(),
            transports: transports, snapshots: snapshots, reconnects: reconnects)
        restoreStore = SessionRestoreStore(fileURL: supportDirectory.appending(path: "sessions.json"))
        self.pathMonitor = pathMonitor

        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (SessionManager) -> Void) {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        handler(self)
                    }
                })
        }
        observe(UIApplication.didEnterBackgroundNotification) { $0.appDidEnterBackground() }
        observe(UIApplication.willEnterForegroundNotification) { $0.appWillEnterForeground() }

        // Prompts (clipboard) must not appear above the lock cover.
        lockObserver = app.lock.$isCovered.sink { [weak self] covered in
            // `sink` runs before the property changes; use the new value.
            self?.updatePresentation(covered: covered)
        }

        pathMonitor.start { [weak self] path in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.pathUpdated(path) }
            }
        }
    }

    // MARK: Reading

    var active: SessionModel? { activeID.flatMap(session) }

    func session(_ id: SessionID) -> SessionModel? {
        sessions.first { $0.id == id }
    }

    func sessions(forProfile id: String) -> [SessionModel] {
        sessions.filter { $0.profileID == id }
    }

    func entry(_ id: SessionID) -> SessionListEntry? { list.entry(id) }

    /// This build can connect the profile (its transport kind has a provider).
    func canOpen(_ profile: Profile) -> Bool {
        services.transports.provider(for: profile.transport) != nil
    }

    /// A session that is not on screen has news (output, bell, a waiting clipboard request).
    var hasBackgroundBadge: Bool {
        list.hasBackgroundBadge || sessions.contains { $0.hasHeldClipboardRequest && !list.isVisible($0.id) }
    }

    // MARK: Opening and closing

    /// Opens a new session for a profile and shows it. `startup` replaces the profile's
    /// startup command for this session only.
    @discardableResult
    func open(_ profile: Profile, startup: SessionStartup? = nil) -> SessionModel? {
        guard services.transports.provider(for: profile.transport) != nil else {
            app.notice = Notice(
                title: "Unsupported transport",
                message: "This build cannot connect “\(profile.transport.rawValue)” profiles. Edit the profile and choose SSH or Mosh.")
            return nil
        }
        let session = add(profile, startup: startup, restored: false, activate: true)
        showTerminal()
        saveRestoreState()
        return session
    }

    private func add(
        _ profile: Profile, startup: SessionStartup?, restored: Bool, activate: Bool, resumeKey: String? = nil
    ) -> SessionModel {
        let id = list.add(
            profileID: profile.id, name: profile.name, detail: startup?.detail, activate: activate, now: .now)
        let session = SessionModel(
            id: id, resolved: SessionProfile(profile: profile, configuration: app.configuration), startup: startup,
            restored: restored, grid: grid ?? TerminalSize(cols: 80, rows: 24), services: services,
            resumeKey: resumeKey)
        session.manager = self
        if pathTracker.isOffline { session.networkChanged(satisfied: false) }
        sessions.append(session)
        activeID = list.activeID
        // With a known grid the session connects now; the very first one waits for the
        // terminal view's first layout, so its pty request carries the real size.
        if grid != nil { session.startIfNeeded() }
        updatePresentation()
        return session
    }

    /// Closes a session for good and removes it from the list. When it was on screen its
    /// neighbour takes over; after the last one the home screen is shown.
    func close(_ id: SessionID) {
        guard let session = session(id) else { return }
        session.shutdown()
        sessions.removeAll { $0.id == id }
        activeID = list.remove(id)
        if sessions.isEmpty {
            isTerminalShown = false
            pickerShown = false
            menuShown = false
            app.reloadIfChangedOutside()
        }
        updatePresentation()
        saveRestoreState()
    }

    // MARK: Switching

    func activate(_ id: SessionID) {
        guard list.activate(id) else { return }
        activeID = id
        updatePresentation()
    }

    /// Shows the terminal with the active session (or with `id`).
    func showTerminal(_ id: SessionID? = nil) {
        if let id { activate(id) }
        guard activeID != nil else { return }
        isTerminalShown = true
        updatePresentation()
    }

    /// Back to the home screen. The sessions stay connected.
    func showHome() {
        pickerShown = false
        menuShown = false
        isTerminalShown = false
        updatePresentation()
        app.reloadIfChangedOutside()
    }

    /// The key bar's and the gestures' session actions.
    func handle(_ effect: InputEffect) {
        switch effect {
        case .openSessionPicker:
            pickerShown = true
        case .openMenu:
            if isTerminalShown, !pickerShown { menuShown = true }
        case .switchSession(let target):
            if let id = list.target(target) {
                activate(id)
                if let label = list.positionLabel(id) { toast(label) }
            } else if case .index(let position) = target, position < 1 || position > list.count {
                toast("There is no session \(position).")
            } else if list.count < 2 {
                toast("No other session is open.")
            }
        default:
            break
        }
    }

    func toast(_ text: String) {
        terminal?.terminalView.showToast(text)
    }

    private func pickerShownChanged(from old: Bool) {
        guard old != pickerShown else { return }
        if pickerShown {
            keyboardWasUpForPicker = terminal?.terminalView.isFirstResponder ?? false
        } else if keyboardWasUpForPicker, isTerminalShown {
            keyboardWasUpForPicker = false
            // After the sheet is gone.
            DispatchQueue.main.async { [weak self] in
                _ = self?.terminal?.terminalView.becomeFirstResponder()
            }
        }
    }

    private func menuShownChanged(from old: Bool) {
        guard old != menuShown else { return }
        if menuShown {
            keyboardWasUpForMenu = terminal?.terminalView.isFirstResponder ?? false
        } else if keyboardWasUpForMenu, isTerminalShown {
            keyboardWasUpForMenu = false
            // After the sheet is gone.
            DispatchQueue.main.async { [weak self] in
                _ = self?.terminal?.terminalView.becomeFirstResponder()
            }
        }
    }

    /// The terminal view gained or lost the keyboard.
    func keyboardChanged(shown: Bool) {
        if keyboardShown != shown { keyboardShown = shown }
    }

    /// For the menu's "Show keyboard" / "Hide keyboard": while the menu sheet is up the
    /// keyboard is down for the sheet's sake, so what counts is how it was before.
    var keyboardShownForMenu: Bool { menuShown ? keyboardWasUpForMenu : keyboardShown }

    // MARK: Presentation (which session may show prompts and collects no badges)

    private func updatePresentation(covered: Bool? = nil) {
        let covered = covered ?? app.lock.isCovered
        let visible = isTerminalShown && !covered
        list.setActiveVisible(visible)
        for session in sessions {
            session.setPresentable(visible && session.id == activeID)
        }
        objectWillChange.send()
    }

    // MARK: Session events

    /// A session's state or badge changed: redraw lists that show it.
    func sessionChanged(_ session: SessionModel) {
        objectWillChange.send()
        // A session that ended or started is (not) worth restoring.
        saveRestoreState()
    }

    func noteOutput(_ id: SessionID) {
        let hadBadge = list.entry(id)?.hasUnseenOutput
        list.noteOutput(id, at: .now)
        if list.entry(id)?.hasUnseenOutput != hadBadge { objectWillChange.send() }
    }

    func noteBell(_ id: SessionID) {
        let hadBadge = list.entry(id)?.hasUnseenBell
        list.noteBell(id, at: .now)
        if list.entry(id)?.hasUnseenBell != hadBadge { objectWillChange.send() }
    }

    /// The user typed into the session. Not announced: nothing on screen shows it.
    func noteInput(_ id: SessionID) {
        list.noteInput(id, at: .now)
    }

    /// The terminal view's grid changed: new attempts of every session ask for this size,
    /// and sessions that waited for the first layout start.
    func gridChanged(_ size: TerminalSize) {
        grid = size
        for session in sessions {
            session.gridChanged(size)
            session.startIfNeeded()
        }
    }

    // MARK: Config changes (ADR 0013, change of 2026-11-11)

    /// The config was saved in the app (an editor, the host editor, an import) or reloaded
    /// after a hand edit: every open session resolves its profile again and takes over what
    /// changed, live and without reconnecting. A session whose profile is gone keeps what
    /// it has. Not called for a file that could not be loaded: the sessions then stay on
    /// the last good config.
    func configurationChanged() {
        let configuration = app.configuration
        for session in sessions {
            guard let refresh = session.refreshSettings(from: configuration) else { continue }
            if refresh.updates.contains(.name) { list.rename(session.id, to: session.resolved.profile.name) }
            // The key bar and the terminal view show one session: the one they are bound to.
            if let terminal, terminal.session === session { terminal.settingsChanged(refresh) }
        }
        objectWillChange.send()
    }

    // MARK: Clipboard

    /// "Always for this host": the profile's `clipboard_osc52` becomes `allow`, in the
    /// config file and in every live session of the profile.
    func allowClipboardAlways(forProfile id: String, from origin: SessionModel) {
        for session in sessions(forProfile: id) where session !== origin {
            session.clipboardPolicyChanged(.allow)
        }
        var new = app.configuration
        guard let index = new.profiles.firstIndex(where: { $0.id == id }) else { return }
        guard new.profiles[index].clipboardOSC52 != .allow else { return }
        new.profiles[index].clipboardOSC52 = .allow
        app.apply(new) { [weak self] saved in
            if !saved { self?.toast("Allowed until the app ends; the setting could not be saved.") }
        }
    }

    /// Profiles that left the config: passwords typed for them are dropped from memory too.
    /// A password that was typed for this profile and accepted in this run of the app, for
    /// the config sync (ADR 0017), which never asks for one itself.
    func rememberedPassword(forProfileID id: String) -> String? {
        services.secrets.password(forProfileID: id)
    }

    func forgetPasswords(forProfileIDs ids: [String]) {
        for id in ids { services.secrets.forget(profileID: id) }
    }

    // MARK: Lifecycle

    private func appDidEnterBackground() {
        saveRestoreState()
        guard !sessions.isEmpty else { return }
        // A moment for writes that are on their way (the last keystrokes, a resize). iOS
        // suspends the app afterwards; nothing here tries to stay alive longer.
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "flush-session-writes") { [weak self] in
                MainActor.assumeIsolated { self?.endBackgroundTask() }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.endBackgroundTask()
            }
        }
        for session in sessions { session.appEnteredBackground() }
        // Until iOS suspends the app: the last mark before the pause dates its start.
        suspension.ran(at: .now)
        suspensionTicker?.cancel()
        suspensionTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.suspension.ran(at: .now)
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Every session is told at once (they check and reconnect in parallel); the active one
    /// first and with priority in the scheduler: it is the one the user looks at. A session
    /// whose connection may have died while suspended races a new connection against a
    /// probe of the old one (`SessionRuntime`); there is no debounce on this path.
    private func appWillEnterForeground() {
        endBackgroundTask()
        suspensionTicker?.cancel()
        suspensionTicker = nil
        let now = ContinuousClock.now
        let pause = suspension.wake(at: now)
        // A path change that was pending when the app was suspended settles again from now.
        if let wait = pathTracker.wake(now: now) { scheduleSettle(after: wait) }
        guard !sessions.isEmpty else { return }
        reconnects.beginWake()
        for (index, id) in list.reconnectOrder.enumerated() {
            session(id)?.appEnteredForeground(pausedFor: pause, priority: index == 0)
        }
    }

    // MARK: Network

    private func pathUpdated(_ path: NetworkPathSnapshot) {
        guard let wait = pathTracker.update(path, now: .now) else { return }
        scheduleSettle(after: wait)
    }

    private func scheduleSettle(after wait: Duration) {
        pathSettleTask?.cancel()
        pathSettleTask = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, let self else { return }
            switch self.pathTracker.settle(now: .now) {
            case .offline:
                for session in self.sessions { session.networkChanged(satisfied: false) }
            case .online:
                for id in self.list.reconnectOrder { self.session(id)?.networkChanged(satisfied: true) }
            case nil:
                break
            }
        }
    }

    // MARK: Restore

    private func saveRestoreState() {
        // Before the restore ran, the file is the previous run's: keep it.
        guard didRestore else { return }
        let records = sessions.compactMap { session in session.restoreRecord.map { (session.id, $0) } }
        restoreStore.save(
            SessionRestoreState(
                sessions: records.map(\.1), activeIndex: records.firstIndex { $0.0 == activeID },
                terminalShown: isTerminalShown, cols: grid?.cols, rows: grid?.rows))
    }

    /// Opens the sessions that were live when the app was last in the background, if iOS
    /// ended it since. Called once, when the config is usable. Restored sessions connect
    /// without prompts (the app is still locked at this point); one that needs a password
    /// that was only in memory shows "Authentication needed".
    func restoreIfNeeded() {
        guard !didRestore else { return }
        didRestore = true
        guard let state = restoreStore.load() else {
            // Nothing to bring back: no stored Mosh snapshot has a session any more.
            let snapshots = services.snapshots
            Task.detached { await snapshots.prune(keeping: []) }
            return
        }
        if let cols = state.cols, let rows = state.rows, cols > 0, rows > 0, grid == nil {
            grid = TerminalSize(cols: cols, rows: rows)
        }
        var restored: [SessionModel?] = []
        for record in state.sessions {
            guard let profile = app.configuration.profile(id: record.profileID),
                services.transports.provider(for: profile.transport) != nil
            else {
                restored.append(nil)
                continue
            }
            let startup = record.startupCommand.map {
                SessionStartup(command: $0, detail: record.detail ?? "custom")
            }
            // A Mosh session comes back as itself: its snapshot is in the Keychain under
            // the key the record names.
            restored.append(
                add(profile, startup: startup, restored: true, activate: false, resumeKey: record.moshSnapshot))
        }
        // Snapshots of sessions that are not coming back (closed just before the app was
        // ended, or their profile is gone) are of no use to anyone.
        let keys = Set(sessions.compactMap(\.resumeKey))
        let snapshots = services.snapshots
        Task.detached { await snapshots.prune(keeping: keys) }
        if let index = state.activeIndex, restored.indices.contains(index), let session = restored[index] {
            activate(session.id)
        }
        if state.terminalShown, activeID != nil { showTerminal() }
        saveRestoreState()
    }

    // MARK: Zellij sessions (PLAN M5)

    enum ZellijListError: Error {
        /// The server wants a password that is neither saved nor in memory.
        case passwordNeeded
        case message(String)
    }

    /// What an exec channel next to the terminal connections needs: how to sign in to the
    /// profile's host and how its host key is checked. Used for the Zellij session list
    /// and for walking mode's side channel (ADR 0023).
    struct ExecAccess: Sendable {
        let profileID: String
        let config: SSHConnectionConfig
        /// An unknown host is not trusted from here: its key is confirmed when a session is
        /// opened. A changed key fails as always.
        let verifier: TrustOnFirstUseVerifier
        /// A password the user just typed for this; remembered once the server took it.
        fileprivate let typed: String?
        /// The server wanted a password and there was none to offer.
        fileprivate let asked: AskedFlag
    }

    /// The profile's key or password (typed just now, remembered, or saved) and the
    /// known-hosts check, for a connection that shows no prompt.
    func execAccess(for profile: Profile, password typed: String? = nil) async -> Result<ExecAccess, ZellijListError> {
        let plan = ProfileConnectionPlan(profile: profile)
        let secrets = services.secrets
        let passwords = services.passwords
        let asked = AskedFlag()
        let provider = SSHPasswordProvider {
            if let typed { return typed }
            if let remembered = await secrets.password(forProfileID: plan.profileID) { return remembered }
            if let saved = try? await passwords.password(forProfileID: plan.profileID) { return saved }
            asked.set()
            return nil
        }
        do {
            let config = try await ProfileConnector.connectionConfig(
                for: plan, keyStore: services.keyStore, password: provider)
            let verifier = TrustOnFirstUseVerifier(store: services.knownHosts, decideUnknownHost: nil)
            return .success(
                ExecAccess(profileID: plan.profileID, config: config, verifier: verifier, typed: typed, asked: asked))
        } catch {
            return .failure(.message(error.userMessage))
        }
    }

    /// A command ran over `access`: a typed password was right and is remembered (in memory).
    func execSucceeded(_ access: ExecAccess) {
        if let typed = access.typed { services.secrets.remember(typed, forProfileID: access.profileID) }
    }

    /// Why a connection or command over `access` failed, for the user. `fallback` for
    /// anything that is not a transport error.
    func execFailure(_ error: any Error, access: ExecAccess, fallback: String) -> ZellijListError {
        guard let error = error as? TransportError else { return .message(fallback) }
        switch error {
        case .authenticationFailed where access.asked.isSet || access.typed != nil:
            return .passwordNeeded
        case .hostKeyUnknown, .hostKeyRejected:
            return .message("This host's key has not been confirmed yet. Open a session to it once, then try again.")
        default:
            return .message(error.userMessage)
        }
    }

    /// Runs `zellij list-sessions -n` on the profile's host over an exec channel, with the
    /// profile's key or password. `password` is one the user just typed in the picker; it
    /// is remembered (in memory) when the server accepts it.
    func listZellijSessions(for profile: Profile, password typed: String? = nil) async
        -> Result<ZellijSessionListing, ZellijListError>
    {
        let access: ExecAccess
        switch await execAccess(for: profile, password: typed) {
        case .success(let value): access = value
        case .failure(let error): return .failure(error)
        }
        do {
            let result = try await SSHExec.run(
                ZellijSessions.listCommand, config: access.config, hostKeyVerifier: access.verifier,
                options: SSHExecOptions(maxOutputBytes: 256 * 1024, timeout: .seconds(15)))
            execSucceeded(access)
            return .success(
                ZellijSessions.parse(
                    stdout: result.stdoutText, stderr: result.stderrText, exitStatus: result.exitStatus))
        } catch {
            return .failure(execFailure(error, access: access, fallback: "The sessions could not be listed."))
        }
    }
}

/// Set from the password provider (any thread) when it had nothing to offer.
fileprivate final class AskedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
#endif
