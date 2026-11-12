import Synchronization

/// Spreads the reconnects of several sessions after a wake-up: at most `limit` run at once,
/// and the session on screen goes first.
///
/// The session on screen (`priority`) is admitted at once. The others wait until it has
/// resolved its wake-up (its connection answered, or its replacement shows its first
/// screen, or it failed; `priorityResolved`), but never longer than `headStart` after
/// `beginWake`. So its handshake and, more importantly on a slow link, Zellij's repaint of
/// its screen do not share the link with the repaints of sessions nobody looks at; and a
/// session on screen that has nothing to do (a Mosh session) does not hold the others back.
/// Without a wake-up in progress everybody is admitted in order of arrival.
///
/// A slot is held from the start of a session's new connection (speculative or not) until
/// that reconnect is over, whatever its outcome (`release`). Probes take no slot.
public final class ReconnectScheduler: Sendable {
    public let limit: Int
    public let headStart: Duration

    private struct Waiter {
        let id: Int
        let priority: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var running = 0
        var waiting: [Waiter] = []
        /// Admissions that were cancelled before their waiter was registered.
        var cancelled: Set<Int> = []
        var nextID = 0
        /// Others wait for the session on screen until then.
        var headStartUntil: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(
        limit: Int = 4, headStart: Duration = .milliseconds(750),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.limit = max(1, limit)
        self.headStart = headStart
        self.now = now
    }

    deinit {
        state.withLock { $0.timer?.cancel() }
    }

    /// Sessions running a reconnect now.
    public var running: Int { state.withLock { $0.running } }
    /// Sessions waiting for a slot.
    public var waiting: Int { state.withLock { $0.waiting.count } }

    /// The app is back (or the network changed): the session on screen gets its head start.
    public func beginWake() {
        let until = now() + headStart
        state.withLock { state in
            state.headStartUntil = until
            state.timer?.cancel()
            state.timer = Task { [weak self] in
                try? await Task.sleep(for: self?.headStart ?? .zero)
                guard !Task.isCancelled else { return }
                self?.admit()
            }
        }
    }

    /// The session on screen is done with its wake-up: the others may go.
    public func priorityResolved() {
        state.withLock { state in
            state.headStartUntil = nil
            state.timer?.cancel()
            state.timer = nil
        }
        admit()
    }

    /// Waits for a slot. `false` when the task was cancelled while waiting (no slot is held
    /// then). Every `true` must be paired with one `release`.
    public func acquire(priority: Bool) async -> Bool {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let cancelled = state.withLock { state -> Bool in
                    if state.cancelled.remove(id) != nil { return true }
                    state.waiting.append(Waiter(id: id, priority: priority, continuation: continuation))
                    return false
                }
                if cancelled {
                    continuation.resume(returning: false)
                } else {
                    admit()
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiting.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.waiting.remove(at: index)
            }
            waiter?.continuation.resume(returning: false)
        }
    }

    /// Gives a slot back.
    public func release() {
        state.withLock { $0.running = max(0, $0.running - 1) }
        admit()
    }

    /// Lets in whoever may go now.
    private func admit() {
        let time = now()
        let admitted = state.withLock { state -> [Waiter] in
            var admitted: [Waiter] = []
            let headStart = state.headStartUntil.map { time < $0 } ?? false
            while state.running < limit {
                let index =
                    state.waiting.firstIndex(where: \.priority)
                    ?? (headStart ? nil : state.waiting.indices.first)
                guard let index else { break }
                admitted.append(state.waiting.remove(at: index))
                state.running += 1
            }
            return admitted
        }
        for waiter in admitted { waiter.continuation.resume(returning: true) }
    }
}

/// Notices that the process did not run for a while: iOS suspended it. `ContinuousClock`
/// keeps counting while the process is suspended (and while the device sleeps), so the gap
/// between the last sign of running and the next one is the pause.
///
/// The app marks "running" when it goes to the background and then once a second for as
/// long as it still runs there (the short time before iOS suspends it); the first mark
/// after the return gives the pause (`wake`). In the foreground there is nothing to mark:
/// iOS only suspends an app in the background.
public struct SuspensionDetector: Sendable {
    /// The last moment the process was known to run.
    public private(set) var lastRan: ContinuousClock.Instant?

    public init() {}

    /// The process runs now.
    public mutating func ran(at now: ContinuousClock.Instant) {
        lastRan = now
    }

    /// The process runs again after a possible pause: returns how long it did not run
    /// (zero when nothing was marked), and marks now.
    public mutating func wake(at now: ContinuousClock.Instant) -> Duration {
        defer { lastRan = now }
        guard let lastRan else { return .zero }
        return max(.zero, now - lastRan)
    }
}
