import Foundation
import Transport

/// The side channel to one host, as walking mode uses it: exec channels without a PTY.
/// The app's implementation holds one SSH connection and reconnects it; tests script one.
public protocol WalkingHost: Sendable {
    /// Runs a short command and returns its result.
    func run(_ command: String) async throws -> SSHExecResult
    /// Runs a long-lived command; its stdout in chunks as they arrive. The stream ends
    /// when the command does and throws when the channel or the connection fails.
    /// Cancelling the consumer closes the channel.
    func stream(_ command: String) -> AsyncThrowingStream<Data, any Error>
}

/// Follows the agents in the chosen panes of one Zellij session and types into those
/// panes (ADR 0023).
///
/// One `ClaudeSessionCommands.follow` for all panes of the session. When it ends
/// (connection lost) it is started again, with growing pauses; how the agents are found
/// then is not news, and what they said meanwhile is not read out.
public actor WalkingFeed {
    public enum Event: Equatable, Sendable {
        case pane(String, WalkingPaneWatcher.Event)
        case activity(pane: String, WalkingActivity)
        /// The agent in the pane is gone (it ended, or the pane was closed).
        case paneClosed(String)
        /// There is no Claude Code in the pane.
        case noAgent(String)
        /// The first stream never delivered a line (host not reachable, login refused);
        /// it is tried again. Sent once.
        case unreachable
        /// The stream ended; a new one is tried. Sent once per outage.
        case interrupted
        /// Lines arrive again after `interrupted`.
        case resumed
    }

    public enum SendError: Error, Equatable, Sendable {
        /// `zellij action paste` (or the Enter after it) did not succeed.
        case failed(String)
    }

    /// Pauses before the stream is started again: 1 s, 2 s, 4 s … at most 30 s.
    public static func retryDelay(attempt: Int) -> Duration {
        .seconds(min(30, 1 << min(max(attempt, 0), 5)))
    }

    /// Between the paste and Enter, so that a full-screen program reads them as two
    /// inputs (as `VoiceSend.enterDelay`, with a margin for the two commands' start).
    public static let enterDelay = Duration.milliseconds(150)

    private let host: any WalkingHost
    private let session: String
    private let panes: [String]
    private let now: @Sendable () -> Double
    private let sleep: @Sendable (Duration) async throws -> Void
    private var watchers: [String: WalkingPaneWatcher] = [:]
    private var activities: [String: WalkingActivity] = [:]
    /// Panes in which an agent was seen.
    private var present: Set<String> = []
    private var absent: Set<String> = []

    /// - Parameters:
    ///   - now: a monotonic clock in seconds.
    ///   - sleep: suspends; throws when the task is cancelled.
    public init(
        host: any WalkingHost, session: String, panes: [String],
        now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.session = session
        self.panes = panes
        self.now = now
        self.sleep = sleep
    }

    /// Follows the panes until the consuming task is cancelled or the stream is dropped.
    public nonisolated func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task { await self.run(continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Types `text` into `pane` and presses Enter.
    public func send(_ text: String, to pane: String) async throws {
        let paste = try await self.host.run(ZellijPaneCommands.paste(session: self.session, pane: pane, text: text))
        guard paste.exitStatus == 0 else { throw SendError.failed("The message could not be typed into the pane.") }
        try await self.sleep(Self.enterDelay)
        let enter = try await self.host.run(ZellijPaneCommands.enter(session: self.session, pane: pane))
        guard enter.exitStatus == 0 else { throw SendError.failed("Enter could not be pressed in the pane.") }
    }

    // MARK: - The stream

    private func run(_ continuation: AsyncStream<Event>.Continuation) async {
        var attempt = 0
        var interrupted = false
        var everConnected = false
        while !Task.isCancelled {
            var sawFrame = false
            var splitter = LineSplitter()
            // After a restart the first status of each agent is not news.
            for pane in self.panes { self.watchers[pane] = self.watchers[pane].map(Self.restarted) ?? WalkingPaneWatcher() }

            let chunks = self.host.stream(ClaudeSessionCommands.follow(session: self.session, panes: self.panes))
            let ticker = Task { [sleep] in
                while !Task.isCancelled {
                    try await sleep(.milliseconds(500))
                    for event in self.tick() { continuation.yield(event) }
                }
            }
            do {
                for try await chunk in chunks {
                    for line in splitter.append(chunk) {
                        // Any line of ours shows that the stream works, also one with
                        // nothing to say in it.
                        guard line.hasPrefix("T ") || line.hasPrefix("S ") || line.hasPrefix("X ") else { continue }
                        if !sawFrame {
                            sawFrame = true
                            everConnected = true
                            attempt = 0
                            if interrupted {
                                interrupted = false
                                continuation.yield(.resumed)
                            }
                        }
                        guard let event = ClaudeFollowEvent.parse(line: line) else { continue }
                        for out in self.handle(event) { continuation.yield(out) }
                    }
                }
            } catch {
                // The reason is not reported: it may quote the host's output.
            }
            ticker.cancel()
            if Task.isCancelled { break }
            if !interrupted {
                interrupted = true
                continuation.yield(everConnected ? .interrupted : .unreachable)
            }
            do {
                try await self.sleep(Self.retryDelay(attempt: attempt))
            } catch {
                break
            }
            attempt += 1
        }
        continuation.finish()
    }

    /// A watcher that keeps what it has reported and takes the next frame as old.
    private static func restarted(_ watcher: WalkingPaneWatcher) -> WalkingPaneWatcher {
        var copy = watcher
        copy.restart()
        return copy
    }

    private func handle(_ event: ClaudeFollowEvent) -> [Event] {
        switch event {
        case .gone(let pane):
            guard self.watchers[pane] != nil else { return [] }
            // Whatever comes to the pane next starts afresh.
            self.watchers[pane] = WalkingPaneWatcher()
            self.activities[pane] = nil
            if self.present.remove(pane) != nil {
                self.absent.insert(pane)
                return [.paneClosed(pane)]
            }
            // Said once, not after every reconnection.
            return self.absent.insert(pane).inserted ? [.noAgent(pane)] : []
        case .status(let pane, let status):
            guard var watcher = self.watchers[pane] else { return [] }
            self.present.insert(pane)
            self.absent.remove(pane)
            let events = watcher.handle(status: status, time: self.now())
            self.watchers[pane] = watcher
            return self.activityChange(pane, watcher.activity) + events.map { .pane(pane, $0) }
        case .said(let pane, let text):
            guard var watcher = self.watchers[pane] else { return [] }
            self.present.insert(pane)
            self.absent.remove(pane)
            let events = watcher.handle(said: text, time: self.now())
            self.watchers[pane] = watcher
            return events.map { .pane(pane, $0) }
        }
    }

    private func tick() -> [Event] {
        let time = self.now()
        var out: [Event] = []
        for pane in self.panes {
            guard var watcher = self.watchers[pane], watcher.deadline != nil else { continue }
            let events = watcher.tick(time: time)
            self.watchers[pane] = watcher
            out += events.map { .pane(pane, $0) }
        }
        return out
    }

    private func activityChange(_ pane: String, _ activity: WalkingActivity) -> [Event] {
        guard self.activities[pane] != activity else { return [] }
        self.activities[pane] = activity
        return [.activity(pane: pane, activity)]
    }
}
