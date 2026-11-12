#if canImport(UIKit)
import Foundation
import KeyStore
import MoshKit
import MoshammerConfig
import SessionKit
import SwiftUI
import TerminalCore
import Transport

/// Why the password prompt is shown.
struct PasswordPrompt: Equatable {
    enum Reason: Equatable {
        /// The profile signs in with a password.
        case passwordProfile
        /// The server did not accept the profile's key and offers password authentication.
        case keyRefused
        /// The password saved in the Keychain was rejected on the previous attempt.
        case savedPasswordRejected
    }

    var endpoint: String
    var reason: Reason
}

/// A startup command for one session only (a Zellij session chosen in the picker), instead
/// of the profile's `startup_command`.
struct SessionStartup: Equatable {
    var command: String
    /// Shown next to the profile name in the switcher (the Zellij session name).
    var detail: String
}

/// What a session needs from the app. Shared by all sessions.
struct SessionServices {
    let keyStore: any KeyStore
    let knownHosts: any KnownHostsStore
    let passwords: ProfilePasswordStore
    let secrets: SessionSecrets
    let transports: SessionTransportRegistry
    /// The Mosh sessions that can be resumed, in the Keychain (ADR 0011).
    let snapshots: MoshSnapshotStore
    /// Spreads the sessions' reconnects after a wake-up; the session on screen goes first
    /// (ADR 0010, change of 2026-11-11).
    let reconnects: ReconnectScheduler
}

/// One live session (PLAN M5): its connection life (`SessionRuntime`: reconnect rules,
/// engine, transport, pump), its prompts, its clipboard gate and the per-session view
/// options. The UIKit terminal view belongs to the terminal screen and is bound to the
/// session that is on screen; everything a session needs to come back to (engine with
/// scrollback and viewport, input controller state, font and scroll choice) stays here.
@MainActor
final class SessionModel: ObservableObject, Identifiable {
    enum ScrollChoice: String, CaseIterable {
        case wheel
        /// The profile's `up`/`down` scroll keys (offered only when it has them).
        case keys
        case scrollback
    }

    private enum OfferedPassword {
        /// Typed in this attempt's prompt.
        case typed
        /// Typed earlier in this run of the app and accepted then (memory only).
        case remembered
        /// From the Keychain.
        case saved
    }

    nonisolated let id: SessionID

    @Published private(set) var phase = SessionPhase.idle
    /// A one-off remark for the chip ("New shell — the previous one ended").
    @Published private(set) var notice: ReconnectMachine.Notice?
    /// The transport state of the current attempt (host key mismatch details).
    @Published private(set) var transportState = ConnectionState.idle
    @Published private(set) var title = ""
    /// The unknown host key waiting for the user's decision.
    @Published private(set) var hostKeyPrompt: HostKeyPrompt?
    /// The password prompt waiting for the user's answer.
    @Published private(set) var passwordPrompt: PasswordPrompt?
    /// Extra text for the status card (a missing key, a rejected saved password).
    @Published private(set) var note: String?
    /// The OSC 52 prompt (policy `ask`), while this session is on screen.
    @Published private(set) var clipboardPrompt: ClipboardPrompt?
    /// The session was connected at least once: its screen has something worth dimming.
    @Published private(set) var hasConnected = false

    // Mosh (ADR 0011).
    /// The link of a connected Mosh session: is the server heard, and since when not.
    @Published private(set) var link: SessionLinkState?
    /// The server has been silent for so long that the screen may be out of date.
    @Published private(set) var linkIsStale = false
    /// Silent for long although there is a network: offer to start a new session.
    @Published private(set) var offersRestart = false
    /// The profile says Mosh but this session runs over SSH, and why. Stays (and later
    /// reconnects use SSH directly) until `retryMosh()`.
    @Published private(set) var moshFallback: TransportFallback?
    /// `moshFallback` is news: shown in the chip for a few seconds.
    @Published private(set) var fallbackNotice: String?
    /// A Mosh session that is being brought back after the app was ended: since when its
    /// first attempt runs. The chip says "Resuming…" for a moment instead of
    /// "Reconnecting…" (`SessionLinkState.resumeGrace`).
    @Published private(set) var resumingSince: ContinuousClock.Instant?
    /// The connection is being checked (and replaced if dead) after the app came back or the
    /// network changed, since then. Nothing is shown for `SessionWake.grace`.
    @Published private(set) var wakingSince: ContinuousClock.Instant?

    @Published var showHUD = false
    @Published var scrollChoice = ScrollChoice.wheel {
        didSet { if scrollChoice != oldValue { hintAtMoshScrollback() } }
    }
    @Published var font = TerminalFontChoice.system
    @Published var fontSize: CGFloat = 13

    /// The profile with its resolved key bar, gesture map, theme and scroll settings
    /// (`SessionKit.SessionProfile`). Follows the config while the session is open
    /// (`refreshSettings`, ADR 0013).
    var resolved: SessionProfile
    /// How the next connection attempt connects. Follows the profile, except for the
    /// transport kind (`ProfileConnectionPlan.refreshed`).
    private(set) var plan: ProfileConnectionPlan
    /// The session's profile is no longer in the config (deleted, or its id changed). The
    /// session keeps running with the settings it has.
    @Published private(set) var profileMissing = false
    /// The startup command of this session only; `nil` = the profile's.
    let startup: SessionStartup?
    /// Mosh profiles: the key of this session's snapshot in the Keychain, also written to
    /// `sessions.json` so the next process can resume the very session. A random id.
    let resumeKey: String?
    /// Key bar, gesture actions, scrolling and the paste rule as runtime types (M3/M4).
    private(set) var input: SessionInputPlan
    /// The theme's colours; `nil` (the built-in fallback) when the theme is unusable.
    /// Not `@Published`: `applyTheme` announces the change itself.
    var themeColors: TerminalThemeColors?

    /// The connection on screen: the current one, or during a reconnect the previous one
    /// with its last screen.
    private(set) var live: SessionConnection?
    /// The input controller of `live` while the terminal view is bound elsewhere (sticky
    /// modifiers, scroll remainder).
    var savedInput: InputController?
    /// The keyboard was brought up for the first connection.
    var didOfferKeyboard = false

    /// The terminal view attaches to each new live connection.
    var onLiveChanged: ((SessionConnection?) -> Void)?
    /// Output arrived while the display link was paused.
    var onOutputWake: (() -> Void)?
    /// A short message for the terminal's toast.
    var onToast: ((String) -> Void)?

    weak var manager: SessionManager?

    private let services: SessionServices
    private var runtime: SessionRuntime!
    private var gate: ClipboardGate
    /// The session is on screen and the app is not covered (prompts may show).
    private(set) var isPresentable = false
    private var started = false
    private var closed = false
    /// Bumped per attempt; prompts of older attempts are answered "no".
    private var attemptToken = 0
    private var pendingDecision: CheckedContinuation<Bool, Never>?
    private var pendingPassword: CheckedContinuation<String?, Never>?
    private var noticeTask: Task<Void, Never>?
    private var rearmTask: Task<Void, Never>?
    private var fallbackNoticeTask: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    /// Redraws the chip and the dimming when the wake-up grace ends.
    private var wakeGraceTask: Task<Void, Never>?
    private var restartOfferDismissed = false
    private var moshScrollbackHintGiven = false
    /// Output before this time does not set the activity badge (Zellij repainting after a
    /// reconnect).
    private var quietUntil: ContinuousClock.Instant?

    // Password state. Passwords live in memory only, except when the user chose to save one.
    private var offeredPassword: String?
    private var offeredKind: OfferedPassword?
    /// The user ticked "Save in Keychain" for the offered password; saved once it was accepted.
    private var saveOfferedPassword = false
    /// The saved password failed; ask instead of offering it again.
    private var savedPasswordRejected = false
    /// The current attempt showed the password prompt already.
    private var passwordAskedInAttempt = false

    /// - Parameter resumeKey: for a restored Mosh session, the key its snapshot was stored
    ///   under; a new session gets a new one.
    init(
        id: SessionID, resolved: SessionProfile, startup: SessionStartup?, restored: Bool, grid: TerminalSize,
        services: SessionServices, resumeKey: String? = nil
    ) {
        self.id = id
        self.resolved = resolved
        self.startup = startup
        self.services = services
        self.resumeKey = resolved.profile.transport == .mosh ? (resumeKey ?? UUID().uuidString) : nil
        let base = ProfileConnectionPlan(profile: resolved.profile)
        plan = startup.map { base.withStartupCommand($0.command) } ?? base
        input = resolved.inputPlan
        themeColors = TerminalThemeColors(theme: resolved.theme)
        gate = ClipboardGate(policy: resolved.profile.clipboardOSC52, host: plan.host)
        scrollChoice = profileScrollChoice
        // The theme's font; pinch and the options menu change the size for this session.
        font = TerminalFontChoice(family: resolved.theme.fontFamily)
        fontSize = CGFloat(FontSizing.sessionSize(for: resolved.theme))

        let provider = services.transports.provider(for: plan.transport)
        // Runtime events arrive on background tasks; the main queue keeps their order.
        let onMain: @Sendable (@escaping @MainActor (SessionModel) -> Void) -> Void = { [weak self] body in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    body(self)
                }
            }
        }
        runtime = SessionRuntime(
            resumesRemoteSession: plan.startupCommand != nil, restored: restored, size: grid,
            factory: SessionConnectionFactory(resumeStrategy: provider?.resumeStrategy ?? .reconnect) {
                [weak self] mode, size, callbacks in
                guard let self else { return .failure(.cancelled) }
                return await self.makeConnection(mode: mode, size: size, callbacks: callbacks)
            },
            events: SessionRuntime.Events(
                onChange: { onMain { $0.sync() } },
                onTitle: { title in onMain { $0.title = title } },
                onOutput: { onMain { $0.outputArrived() } },
                onBell: { onMain { $0.manager?.noteBell($0.id) } },
                onClipboardWrite: { write in onMain { $0.clipboardRequested(write) } }),
            scheduler: services.reconnects)
    }

    var endpoint: String { plan.endpoint }
    var profileID: String { plan.profileID }
    /// The profile's name, with the Zellij session when the session was opened for one.
    var displayName: String { startup.map { "\(resolved.profile.name) · \($0.detail)" } ?? resolved.profile.name }

    /// The colour behind and around the grid.
    var backgroundColor: TerminalColor { themeColors?.background ?? TerminalTheme.background }

    /// The last screen is shown but not live: dim it. A Mosh session that merely has not
    /// heard its server for a moment is not dimmed; one that has not for a while is.
    /// A connection that is being checked after a wake-up is not dimmed within the grace
    /// (`SessionWake`), and is dimmed after it although it still counts as connected.
    var isDimmed: Bool {
        hasConnected && (phase.looksDisconnected(wakingSince: wakingSince, now: .now) || linkIsStale)
    }

    /// The state chip over the terminal.
    func chip(now: ContinuousClock.Instant) -> SessionChip? {
        phase.chip(
            notice: notice, link: link, fallbackNotice: fallbackNotice, resumingSince: resumingSince,
            wakingSince: wakingSince, now: now)
    }

    /// The chip counts ("No contact for 12 s…", "retry in 5 s"): redraw it every second.
    var chipCounts: Bool {
        if case .waiting = phase { return true }
        // "Resuming…" turns into the phase's own chip after a moment.
        if resumingSince != nil { return true }
        return phase.isConnected && (link?.silentSince != nil || link?.offlineSince != nil)
    }

    /// The state word in lists.
    var stateLabel: String {
        guard phase.isConnected else { return phase.label }
        if let link, link.showsChip(now: .now) { return link.networkAvailable ? "No contact" : "No network" }
        return moshFallback == nil ? phase.label : "Connected over SSH (Mosh unavailable)"
    }

    /// A clipboard request waits until the session is shown (for the switcher).
    var hasHeldClipboardRequest: Bool { gate.hasHeldRequest }

    /// The profile's scroll settings with the mode picked in the options menu. `keys` without
    /// usable scroll keys in the profile stays what the profile says.
    func scrollConfiguration(for choice: ScrollChoice) -> ScrollConfiguration {
        var configuration = input.scroll
        switch choice {
        case .wheel: configuration.mode = .wheel
        case .scrollback: configuration.mode = .scrollback
        case .keys: if let keys = input.keyScrollMode { configuration.mode = keys }
        }
        return configuration
    }

    // MARK: Config changes (ADR 0013, change of 2026-11-11)

    /// The config was saved in the app or reloaded after a hand edit: takes over what
    /// changed for this session (`SessionKit.SessionSettingsRefresh` decides what that is).
    /// Nothing reconnects. The terminal's view controller applies the result to the key bar
    /// and the terminal view when this session is on screen (`settingsChanged`); a session
    /// that is not picks everything up when it is shown.
    func refreshSettings(from configuration: Configuration) -> SessionSettingsRefresh? {
        guard !closed else { return nil }
        let refresh = SessionSettingsRefresh(current: resolved, configuration: configuration)
        if refresh.profileMissing != profileMissing { profileMissing = refresh.profileMissing }
        guard !refresh.updates.isEmpty else { return refresh }

        objectWillChange.send()
        resolved = refresh.settings
        input = refresh.input
        if refresh.updates.contains(.connection) {
            // Read by the next attempt (`makeConnection`), together with `resolved.profile.mosh`.
            plan = plan.refreshed(from: resolved.profile, startupOverride: startup?.command)
        }
        if refresh.updates.contains(.theme) { applyTheme(resolved.theme) }
        if refresh.updates.contains(.moshPrediction), let transport = live?.resumable as? MoshSessionTransport {
            // The running connection follows at once; one that is being made reads the profile.
            let mode = MoshSessionPolicy.prediction(resolved.profile.moshPrediction)
            Task { await transport.setPrediction(mode) }
        }
        if refresh.updates.contains(.clipboardPolicy) { clipboardPolicyChanged(resolved.profile.clipboardOSC52) }
        if refresh.updates.contains(.scroll) {
            // An edited scroll mode wins over one picked in the ⋯ menu; a mode that the
            // profile no longer offers falls back to the profile's.
            if refresh.scrollModeChanged || (scrollChoice == .keys && input.keyScrollMode == nil) {
                scrollChoice = profileScrollChoice
            }
        }
        // The input controller of a session that is not on screen: a sticky modifier whose
        // key is gone could never be turned off.
        _ = savedInput?.clearModifiers(except: refresh.stickyModifiers)
        return refresh
    }

    /// The scroll mode the profile asks for.
    private var profileScrollChoice: ScrollChoice {
        switch input.scroll.mode {
        case .wheel: .wheel
        case .keys: .keys
        case .scrollback: .scrollback
        }
    }

    // MARK: Life

    /// The terminal's grid size, for the pty request of new attempts.
    func gridChanged(_ size: TerminalSize) {
        runtime.setSize(size)
    }

    /// Connects once.
    func startIfNeeded() {
        guard !started, !closed else { return }
        started = true
        runtime.start()
    }

    /// Retry / Reopen / Sign in / "Reconnect now": one attempt that may show prompts.
    func retry() {
        guard !closed else { return }
        started = true
        // A deliberate retry after "the saved password was not accepted" asks for it.
        note = nil
        runtime.userRetry()
    }

    /// Ends the session for good.
    func shutdown() {
        guard !closed else { return }
        closed = true
        attemptToken += 1
        answerHostKeyPrompt(trust: false)
        answerPasswordPrompt(nil, save: false)
        noticeTask?.cancel()
        rearmTask?.cancel()
        fallbackNoticeTask?.cancel()
        linkTask?.cancel()
        wakeGraceTask?.cancel()
        offeredPassword = nil
        clipboardPrompt = nil
        runtime.close()
        if let resumeKey {
            // A Mosh session that has no connection right now (restored, not yet resumed)
            // still has a server waiting for it: end that too. A session with a live
            // transport holds its snapshot and cleans up itself.
            let snapshots = services.snapshots
            Task.detached { await MoshSessionTransport.endStoredSession(key: resumeKey, store: snapshots) }
        }
        live?.pump.wakeLatch.disarm()
        live = nil
        savedInput = nil
        onLiveChanged?(nil)
    }

    func appEnteredBackground() { runtime.backgrounded() }
    /// - Parameters:
    ///   - pausedFor: how long the app was suspended (`SuspensionDetector`).
    ///   - priority: the session on screen: it goes first (`ReconnectScheduler`).
    func appEnteredForeground(pausedFor: Duration?, priority: Bool) {
        runtime.foregrounded(pausedFor: pausedFor, priority: priority)
    }
    func networkChanged(satisfied: Bool) { runtime.networkChanged(satisfied: satisfied) }

    /// What is needed to bring the session back after the app was ended; `nil` for a
    /// session that is over. For Mosh it names the Keychain snapshot (never its content).
    var restoreRecord: SessionRestoreRecord? {
        switch phase {
        case .idle, .ended, .remoteEnded: nil
        default:
            SessionRestoreRecord(
                profileID: profileID, startupCommand: startup?.command, detail: startup?.detail,
                moshSnapshot: resumeKey)
        }
    }

    // MARK: Mosh (ADR 0011)

    /// The session runs over the SSH fallback: try Mosh again, now. Replaces the connection
    /// (Zellij re-attaches; a plain shell is a new one).
    func retryMosh() {
        guard !closed, moshFallback != nil else { return }
        moshFallback = nil
        fallbackNotice = nil
        fallbackNoticeTask?.cancel()
        note = nil
        runtime.restart()
    }

    /// The Mosh server stays silent: give up on it and start a new session.
    func startNewSession() {
        guard !closed else { return }
        note = nil
        runtime.restart()
    }

    /// "Keep waiting": no offer until the server was heard again.
    func dismissRestartOffer() {
        restartOfferDismissed = true
        offersRestart = false
    }

    private func linkChanged() {
        linkTask?.cancel()
        let now = ContinuousClock.now
        if link?.silentSince == nil { restartOfferDismissed = false }
        let stale = link?.isStale(now: now) ?? false
        if linkIsStale != stale { linkIsStale = stale }
        let offer = !restartOfferDismissed && (link?.offersRestart(now: now) ?? false)
        if offersRestart != offer { offersRestart = offer }
        // The answers change with time alone: look again when the next one is due.
        guard let next = link?.nextChange(after: now) else { return }
        linkTask = Task { [weak self] in
            try? await Task.sleep(until: next + .milliseconds(20), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.linkChanged()
        }
    }

    private func fallbackChanged(_ fallback: TransportFallback) {
        moshFallback = fallback
        // Why, once; the reason stays in the session list.
        fallbackNotice = fallback.notice
        fallbackNoticeTask?.cancel()
        fallbackNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.fallbackNotice = nil
        }
    }

    /// Mosh synchronizes the screen, not the byte stream: the local scrollback only holds
    /// what happened to scroll past in the frames that arrived. Said once per session when
    /// local scrollback is the scroll mode; the mode is not changed.
    private func hintAtMoshScrollback() {
        guard !moshScrollbackHintGiven, scrollChoice == .scrollback, link != nil, isPresentable, let onToast
        else { return }
        moshScrollbackHintGiven = true
        onToast("Mosh keeps no scrollback: local scrollback is patchy.\nUse Zellij's (⋯ › Scroll › Wheel events).")
    }

    // MARK: Runtime → UI

    private func sync() {
        let snapshot = runtime.snapshot
        if snapshot.live?.pump !== live?.pump {
            live?.pump.wakeLatch.disarm()
            live = snapshot.live
            savedInput = nil
            onLiveChanged?(live)
            armForBackgroundActivity()
        }
        if transportState != snapshot.transportState { transportState = snapshot.transportState }
        if link != snapshot.link {
            let wasRoaming = link != nil
            link = snapshot.link
            linkChanged()
            if link != nil, !wasRoaming {
                // Connected over Mosh (again).
                moshFallback = nil
                fallbackNotice = nil
                hintAtMoshScrollback()
            }
        }
        if resumingSince != snapshot.resumingSince { resumingSince = snapshot.resumingSince }
        if wakingSince != snapshot.wakingSince {
            wakingSince = snapshot.wakingSince
            wakeGraceTask?.cancel()
            if let since = wakingSince {
                // The chip and the dimming change with time alone when the grace ends.
                wakeGraceTask = Task { [weak self] in
                    try? await Task.sleep(until: since + SessionWake.grace + .milliseconds(10), clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.objectWillChange.send()
                }
            }
        }
        if let fallback = snapshot.fallback, fallback != moshFallback { fallbackChanged(fallback) }
        if notice != snapshot.notice {
            notice = snapshot.notice
            if notice != nil { scheduleNoticeEnd() }
        }
        guard phase != snapshot.phase else { return }
        let old = phase
        phase = snapshot.phase
        phaseChanged(from: old)
        manager?.sessionChanged(self)
    }

    /// Says `text` with VoiceOver when this session is the one on screen. State changes
    /// and prompts appear without the user doing anything, and the chip or card they show
    /// up in is not where the VoiceOver cursor is. Never called with terminal content.
    private func announce(_ text: String) {
        guard isPresentable, UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func phaseChanged(from old: SessionPhase) {
        announce(stateLabel)
        if phase.isSettled || phase.isConnected {
            // No attempt is running: nothing may still be asking.
            answerHostKeyPrompt(trust: false)
            answerPasswordPrompt(nil, save: false)
        }
        switch phase {
        case .connected:
            hasConnected = true
            note = nil
            quietUntil = .now + .seconds(3)
            passwordAccepted()
        case .needsUser(.authentication):
            passwordRejected()
        case .connecting, .reconnecting:
            if case .needsUser = old { note = nil }
        default:
            break
        }
    }

    private func scheduleNoticeEnd() {
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.runtime.clearNotice()
        }
    }

    // MARK: Activity

    private func outputArrived() {
        // Wake the terminal view whenever it is bound to this session, also under the lock
        // cover: it re-arms the latch itself when it goes idle again.
        onOutputWake?()
        // The repaint right after a (re)connect is not news.
        if isPresentable || quietUntil.map({ ContinuousClock.now >= $0 }) ?? true { manager?.noteOutput(id) }
        guard !isPresentable else { return }
        // Not on screen: listen again in a moment, so a busy background session costs one
        // main-queue hop per second, not one per chunk.
        rearmTask?.cancel()
        rearmTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.armForBackgroundActivity()
        }
    }

    /// While the session is not on screen nobody draws it, so nobody arms the pump's wake
    /// latch; arm it here to hear about output for the activity badge.
    func armForBackgroundActivity() {
        guard !isPresentable, !closed else { return }
        live?.pump.wakeLatch.arm()
    }

    /// The session came on screen or left it, or the app lock covered or uncovered the app.
    func setPresentable(_ presentable: Bool) {
        guard presentable != isPresentable else { return }
        isPresentable = presentable
        if presentable {
            rearmTask?.cancel()
            // Whatever arrived meanwhile is drawn now.
            onOutputWake?()
            if let prompt = gate.becamePresentable(now: .now) { clipboardPrompt = prompt }
            hintAtMoshScrollback()
        } else {
            gate.becameHidden()
            clipboardPrompt = nil
            armForBackgroundActivity()
        }
    }

    // MARK: Clipboard (OSC 52 set; PLAN M7)

    private func clipboardRequested(_ write: TerminalClipboardWrite) {
        switch gate.receive(write, presentable: isPresentable, now: .now) {
        case .write(let text):
            copy(text)
        case .prompt(let prompt):
            clipboardPrompt = prompt
            announce("Copy to clipboard? \(prompt.message)")
        case .held:
            manager?.sessionChanged(self)
        case .rejected(let rejection):
            if isPresentable, let text = ClipboardGate.toast(for: rejection) { onToast?(text) }
        }
    }

    /// The pasteboard write. The text is terminal content: it is never logged or shown.
    ///
    /// Written like any copy on iOS: no expiry, and not local-only, so Universal Clipboard
    /// carries it to the user's other devices as it does for a copy in any app. A remote
    /// program copies on the user's behalf (and only after the profile's `clipboard_osc52`
    /// policy let it); a copy that silently did not arrive on the Mac, or vanished after a
    /// minute, would be the surprise. See docs/security-audit.md, "Pasteboard".
    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        if isPresentable { onToast?(ClipboardGate.copiedToast(characterCount: text.count)) }
    }

    func answerClipboardPrompt(_ answer: ClipboardAnswer) {
        let resolution = gate.answer(answer)
        clipboardPrompt = nil
        if let text = resolution.text { copy(text) }
        if resolution.persistAllow { manager?.allowClipboardAlways(forProfile: profileID, from: self) }
    }

    /// Another session of the same profile chose "Always for this host".
    func clipboardPolicyChanged(_ policy: ClipboardPolicy) {
        let resolution = gate.setPolicy(policy)
        clipboardPrompt = gate.prompt
        if let text = resolution.text { copy(text) }
        manager?.sessionChanged(self)
    }

    // MARK: One connection attempt

    /// Builds engine, transport and pump for an attempt. Automatic attempts (reconnects)
    /// never show a prompt: a missing password or an unknown host key fails the attempt and
    /// the session waits for the user ("Authentication needed").
    private func makeConnection(
        mode: ReconnectMachine.ConnectMode, size: TerminalSize, callbacks: TerminalSessionPump.Callbacks
    ) async -> Result<SessionConnection, TransportError> {
        guard !closed else { return .failure(.cancelled) }
        attemptToken += 1
        let token = attemptToken
        let interactive = mode != .automatic
        answerHostKeyPrompt(trust: false)
        answerPasswordPrompt(nil, save: false)
        offeredPassword = nil
        offeredKind = nil
        saveOfferedPassword = false
        passwordAskedInAttempt = false

        guard let provider = services.transports.provider(for: plan.transport) else {
            note = "This build has no \(plan.transport.rawValue) transport."
            return .failure(.invalidConfiguration(detail: "unsupported transport"))
        }

        let engine: GhosttyTerminalEngine
        do {
            engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
        } catch {
            return .failure(.invalidConfiguration(detail: "the terminal could not be created"))
        }
        engine.setDefaultColors(
            foreground: themeColors?.foreground ?? TerminalTheme.foreground, background: backgroundColor,
            cursor: themeColors?.cursor)
        if let palette = themeColors?.palette256 { try? engine.setPalette(palette) }

        let verifier = TrustOnFirstUseVerifier(store: services.knownHosts) { [weak self] prompt in
            await self?.decide(prompt, token: token, interactive: interactive) ?? false
        }
        let password = SSHPasswordProvider { [weak self] in
            await self?.providePassword(token: token, interactive: interactive)
        }
        let transport: any TerminalTransport
        do {
            transport = try await provider.makeTransport(
                SessionTransportRequest(
                    plan: plan, size: size, keyStore: services.keyStore, password: password,
                    hostKeyVerifier: verifier, mosh: resolved.profile.mosh,
                    moshPrediction: resolved.profile.moshPrediction, resumeKey: resumeKey,
                    plainOnly: moshFallback != nil, automatic: mode == .automatic))
        } catch {
            guard token == attemptToken else { return .failure(.cancelled) }
            note = error.userMessage
            return .failure(.invalidConfiguration(detail: "the profile's key is not usable"))
        }
        guard token == attemptToken, !closed else { return .failure(.cancelled) }
        return .success(
            SessionConnection(
                engine: engine,
                pump: TerminalSessionPump(engine: engine, transport: transport, initialSize: size, callbacks: callbacks),
                resumable: transport as? any ResumableTransport))
    }

    // MARK: Host key prompt

    private func decide(_ prompt: HostKeyPrompt, token: Int, interactive: Bool) async -> Bool {
        guard token == attemptToken, interactive else { return false }
        return await withCheckedContinuation { continuation in
            pendingDecision?.resume(returning: false)
            pendingDecision = continuation
            hostKeyPrompt = prompt
            announce("Unknown host. Check the key's fingerprint before trusting it.")
        }
    }

    /// The user's answer to the unknown-host prompt.
    func answerHostKeyPrompt(trust: Bool) {
        hostKeyPrompt = nil
        pendingDecision?.resume(returning: trust)
        pendingDecision = nil
    }

    // MARK: Password

    /// Called by the transport when the server asks for a password: one that was typed and
    /// accepted earlier in this run of the app (memory only), else the saved one, else, for
    /// an attempt the user started, a prompt. `nil` skips password authentication.
    private func providePassword(token: Int, interactive: Bool) async -> String? {
        guard token == attemptToken else { return nil }
        // One attempt of a Mosh session can sign in twice (the bootstrap, then the SSH
        // fallback or the host check). The second time only happens after the server
        // accepted the first, so what was typed then is offered again instead of asking.
        if offeredKind == .typed, let offeredPassword { return offeredPassword }
        // …and a prompt that was cancelled is not shown a second time.
        if passwordAskedInAttempt { return nil }
        if let remembered = services.secrets.password(forProfileID: profileID) {
            offeredPassword = remembered
            offeredKind = .remembered
            return remembered
        }
        if !savedPasswordRejected {
            let saved = try? await services.passwords.password(forProfileID: profileID)
            guard token == attemptToken else { return nil }
            if let saved {
                offeredPassword = saved
                offeredKind = .saved
                return saved
            }
        }
        // A reconnect never asks: the chip says "Authentication needed" instead.
        guard interactive else { return nil }
        let reason: PasswordPrompt.Reason
        if savedPasswordRejected {
            reason = .savedPasswordRejected
        } else if case .key = plan.authentication {
            reason = .keyRefused
        } else {
            reason = .passwordProfile
        }
        passwordAskedInAttempt = true
        let typed: String? = await withCheckedContinuation { continuation in
            pendingPassword?.resume(returning: nil)
            pendingPassword = continuation
            passwordPrompt = PasswordPrompt(endpoint: plan.endpoint, reason: reason)
            announce("Password needed for \(plan.endpoint)")
        }
        guard token == attemptToken, let typed else { return nil }
        offeredPassword = typed
        offeredKind = .typed
        return typed
    }

    /// The user's answer to the password prompt; `nil` = cancelled.
    func answerPasswordPrompt(_ password: String?, save: Bool) {
        passwordPrompt = nil
        saveOfferedPassword = password != nil && save
        pendingPassword?.resume(returning: password)
        pendingPassword = nil
    }

    private func passwordAccepted() {
        guard let password = offeredPassword, let kind = offeredKind else { return }
        offeredPassword = nil
        savedPasswordRejected = false
        // Kept for reconnects and other sessions of the profile, for the life of the process.
        if kind != .saved { services.secrets.remember(password, forProfileID: profileID) }
        guard saveOfferedPassword else { return }
        saveOfferedPassword = false
        let (passwords, id) = (services.passwords, profileID)
        Task {
            do {
                try await passwords.save(password, forProfileID: id)
            } catch {
                self.onToast?("The password could not be saved in the Keychain.")
            }
        }
    }

    private func passwordRejected() {
        defer {
            offeredPassword = nil
            offeredKind = nil
        }
        switch offeredKind {
        case .saved:
            savedPasswordRejected = true
            note = "The saved password was not accepted. Tap Sign in to enter the current one."
        case .remembered, .typed:
            services.secrets.forget(profileID: profileID)
            note = "The password was not accepted."
        case nil:
            break
        }
    }
}

#endif
