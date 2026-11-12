/// The app lock settings from `[app]` in the config (ADR 0003).
public struct AppLockSettings: Equatable, Sendable {
    /// `app.lock_enabled`.
    public var enabled: Bool
    /// `app.lock_timeout_seconds`: lock when the app was in the background at least this long.
    /// 0 = every time.
    public var timeoutSeconds: Int

    public init(enabled: Bool = true, timeoutSeconds: Int = 60) {
        self.enabled = enabled
        self.timeoutSeconds = timeoutSeconds
    }
}

/// The rules of the app-level lock, without any UI or system API. The app feeds it lifecycle
/// events and authentication results and shows what it says.
///
/// - The app starts locked.
/// - It locks again when it returns from the background after `timeoutSeconds` or more
///   (0 = always). Being merely inactive (app switcher, Control Centre, a system prompt)
///   never locks.
/// - While the app is inactive its content is covered, so the app-switcher snapshot shows
///   nothing (`isCovered`), whether or not the lock is on.
/// - Authentication is requested automatically once per lock (on launch, or on return from the
///   background). After a failed or cancelled attempt the user has to ask for another one
///   (`unlockRequested`); otherwise a cancelled Face ID prompt would come straight back.
/// - With the lock off, or when the device cannot authenticate (no passcode set), the app
///   never locks.
///
/// Locking does not touch connections.
public struct AppLockMachine: Sendable {
    public enum Effect: Equatable, Sendable {
        /// Show the system authentication prompt, then call `authenticationFinished`.
        case authenticate
    }

    public private(set) var isLocked: Bool
    /// The app is not active (app switcher, a system prompt, on its way to the background).
    public private(set) var isInactive = false
    /// An authentication prompt is on screen.
    public private(set) var isAuthenticating = false

    /// Whether the cover hides the app's content.
    public var isCovered: Bool { isLocked || isInactive }

    private var settings: AppLockSettings
    private var authenticationAvailable: Bool
    private var backgroundedAt: ContinuousClock.Instant?
    private var promptOnActivation: Bool
    private var expectsSystemPrompt = false
    private let now: @Sendable () -> ContinuousClock.Instant

    /// - Parameters:
    ///   - authenticationAvailable: the device can authenticate its owner (a passcode is set).
    ///   - now: a clock that keeps running while the device sleeps.
    public init(
        settings: AppLockSettings, authenticationAvailable: Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.settings = settings
        self.authenticationAvailable = authenticationAvailable
        self.now = now
        let effective = settings.enabled && authenticationAvailable
        isLocked = effective
        promptOnActivation = effective
    }

    /// The lock is on and usable.
    public var isEffective: Bool { settings.enabled && authenticationAvailable }

    /// The app is about to trigger a system prompt of its own (iOS's "Allow Paste"
    /// question, a permission alert). Such a prompt makes the app inactive while the
    /// user is still looking at it, so the cover is not shown for that spell of
    /// inactivity. A real trip to the background still covers at once.
    public mutating func systemPromptExpected(_ expected: Bool) {
        expectsSystemPrompt = expected
    }

    public mutating func willResignActive() {
        if expectsSystemPrompt { return }
        isInactive = true
    }

    public mutating func didEnterBackground() {
        expectsSystemPrompt = false
        isInactive = true
        if backgroundedAt == nil { backgroundedAt = now() }
    }

    public mutating func didBecomeActive() -> Effect? {
        isInactive = false
        expectsSystemPrompt = false
        if let since = backgroundedAt {
            backgroundedAt = nil
            if isEffective, !isLocked, now() - since >= .seconds(settings.timeoutSeconds) {
                isLocked = true
            }
            // Also when it was locked already: coming back is a reason to ask again.
            if isLocked { promptOnActivation = true }
        }
        guard isLocked, promptOnActivation, !isAuthenticating else { return nil }
        promptOnActivation = false
        isAuthenticating = true
        return .authenticate
    }

    /// The Unlock button.
    public mutating func unlockRequested() -> Effect? {
        guard isLocked, !isAuthenticating else { return nil }
        promptOnActivation = false
        isAuthenticating = true
        return .authenticate
    }

    public mutating func authenticationFinished(success: Bool) {
        isAuthenticating = false
        guard success else { return }
        isLocked = false
        promptOnActivation = false
        // Some authentication UI (passcode entry) may count as a trip to the background; it
        // must not lock the app again right away.
        backgroundedAt = nil
    }

    /// Settings were edited, or the device's ability to authenticate changed. Turning the lock
    /// off unlocks; turning it on takes effect at the next return from the background.
    public mutating func update(settings: AppLockSettings, authenticationAvailable: Bool) {
        self.settings = settings
        self.authenticationAvailable = authenticationAvailable
        if !isEffective {
            isLocked = false
            promptOnActivation = false
        }
    }
}
