#if canImport(UIKit)
import SessionKit
import SwiftUI

/// The app-level lock (ADR 0003): feeds app lifecycle events into `AppLockMachine`, shows the
/// system authentication prompt when it asks, and keeps an opaque cover over the app while it
/// is locked or inactive.
///
/// The cover is a window of its own above the app's window, so it also hides sheets, alerts
/// and the share sheet, and it is in place before iOS takes the app-switcher snapshot.
/// Locking does not close connections.
@MainActor
final class AppLockController: ObservableObject {
    @Published private(set) var isLocked: Bool
    @Published private(set) var isCovered: Bool
    @Published private(set) var isAuthenticating = false
    /// The device can authenticate its owner (a passcode is set). Without it the lock is off.
    @Published private(set) var authenticationAvailable: Bool

    private var machine: AppLockMachine
    private var settings: AppLockSettings
    private var coverWindow: UIWindow?
    private var observers: [any NSObjectProtocol] = []
    private var sawActivation = false

    init(settings: AppLockSettings) {
        self.settings = settings
        let available = DeviceAuthentication.isAvailable()
        authenticationAvailable = available
        machine = AppLockMachine(settings: settings, authenticationAvailable: available)
        isLocked = machine.isLocked
        isCovered = machine.isCovered
        Self.current = self

        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (AppLockController) -> Void) {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        handler(self)
                    }
                })
        }
        observe(UIApplication.willResignActiveNotification) { $0.willResignActive() }
        observe(UIApplication.didEnterBackgroundNotification) { $0.didEnterBackground() }
        observe(UIApplication.didBecomeActiveNotification) { $0.didBecomeActive() }
        // The keyboard's window floats above the cover: nothing may be typed while locked.
        observe(UIResponder.keyboardDidShowNotification) { if $0.machine.isLocked { $0.dismissKeyboard() } }
    }

    /// Called when the root view appears: covers the case that the app was already active
    /// before this object existed.
    func rootViewAppeared() {
        syncCover()
        if !sawActivation, UIApplication.shared.applicationState == .active { didBecomeActive() }
    }

    /// The lock settings changed (settings screen, or a hand-edited config was reloaded).
    func update(settings: AppLockSettings) {
        self.settings = settings
        authenticationAvailable = DeviceAuthentication.isAvailable()
        machine.update(settings: settings, authenticationAvailable: authenticationAvailable)
        publish()
    }

    /// The controller of the running app, for code that is about to cause a system prompt.
    private(set) static weak var current: AppLockController?

    /// Runs `body`, which may make iOS show a prompt of its own (reading the pasteboard
    /// shows "Allow Paste"). The app turns inactive while such a prompt is up; the cover
    /// stays away for that, so the screen does not flash. Going to the background still
    /// covers at once.
    static func withSystemPromptExpected<T>(_ body: () -> T) -> T {
        guard let lock = current else { return body() }
        lock.machine.systemPromptExpected(true)
        defer {
            // No prompt came, or it is over and the app is active again.
            if UIApplication.shared.applicationState == .active {
                lock.machine.systemPromptExpected(false)
            }
        }
        return body()
    }

    /// Asks for Face ID or the passcode for one action (exporting a private key), with the
    /// cover kept away while the system prompt is up. `true` also when the device has no
    /// passcode: then nothing can confirm the owner, as for the app lock.
    static func confirmOwner(reason: String) async -> Bool {
        guard DeviceAuthentication.isAvailable() else { return true }
        current?.machine.systemPromptExpected(true)
        let success = await DeviceAuthentication.authenticate(reason: reason)
        if let lock = current, UIApplication.shared.applicationState == .active {
            lock.machine.systemPromptExpected(false)
        }
        return success
    }

    /// The Unlock button.
    func unlock() {
        run(machine.unlockRequested())
        publish()
    }

    // MARK: Lifecycle

    private func willResignActive() {
        machine.willResignActive()
        publish()
    }

    private func didEnterBackground() {
        machine.didEnterBackground()
        publish()
    }

    private func didBecomeActive() {
        sawActivation = true
        // A passcode may have been set or removed while the app was away.
        let available = DeviceAuthentication.isAvailable()
        if available != authenticationAvailable {
            authenticationAvailable = available
            machine.update(settings: settings, authenticationAvailable: available)
        }
        let effect = machine.didBecomeActive()
        publish()
        run(effect)
    }

    private func run(_ effect: AppLockMachine.Effect?) {
        guard effect == .authenticate else { return }
        isAuthenticating = true
        Task {
            let success = await DeviceAuthentication.authenticate(reason: "Unlock Moshammer")
            self.machine.authenticationFinished(success: success)
            self.publish()
        }
    }

    private func publish() {
        let wasLocked = isLocked
        if isLocked != machine.isLocked { isLocked = machine.isLocked }
        if isCovered != machine.isCovered { isCovered = machine.isCovered }
        if isAuthenticating != machine.isAuthenticating { isAuthenticating = machine.isAuthenticating }
        if isLocked, !wasLocked { dismissKeyboard() }
        syncCover()
    }

    /// Takes the keyboard away from the terminal (or any text field of the app).
    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: Cover window

    /// Shows or hides the cover window. Done synchronously inside the lifecycle notifications,
    /// so the cover is on screen before the app-switcher snapshot is taken.
    private func syncCover() {
        if coverWindow == nil, let scene = Self.windowScene() {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            let host = UIHostingController(rootView: LockCoverView(lock: self))
            host.view.backgroundColor = .black
            window.rootViewController = host
            window.isHidden = true
            coverWindow = window
        }
        guard let coverWindow else { return }
        if coverWindow.isHidden == machine.isCovered { coverWindow.isHidden = !machine.isCovered }
    }

    private static func windowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// What is shown instead of the app while it is locked or inactive: nothing of the app's
/// content, and an Unlock button when locked.
struct LockCoverView: View {
    @ObservedObject var lock: AppLockController

    var body: some View {
        ZStack {
            // Plain black, like the launch screen.
            Color.black.ignoresSafeArea()
            if lock.isLocked {
                VStack(spacing: 12) {
                    Spacer()
                    Label("Locked", systemImage: "lock.fill")
                        .foregroundStyle(.white.opacity(0.7))
                    Button("Unlock") { lock.unlock() }
                        .buttonStyle(.borderedProminent)
                        .disabled(lock.isAuthenticating)
                }
                .padding(.bottom, 48)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Moshammer")
        .accessibilityAddTraits(.isModal)
    }
}
#endif
