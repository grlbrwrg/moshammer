import Foundation
import Synchronization
import TerminalCore
import Transport

/// Connects one `TerminalTransport` to one `TerminalEngine`.
///
/// - Transport output is fed to the engine on a detached task, never on the
///   main thread (see `TerminalEngine`'s isolation model).
/// - Everything written to the transport goes through one FIFO queue with a
///   single writer task: user input (`sendInput`, `perform`), the engine's pty
///   replies (`TerminalEvent.ptyWrite`) and window-size changes. So bytes
///   reach the transport in the order they were queued, and each producer's
///   own order is kept.
/// - Engine replies queued before the transport is connected are kept and
///   flushed on connect; user input before connect (or after the end) is
///   dropped, unless the runtime holds it (`holdInput`) while it finds out
///   whether a connection survived the app's suspension.
/// - `.titleChanged`, `.bell` and `.clipboardWrite` are reported through
///   `Callbacks`. Nothing is written to a pasteboard from here (the policy is
///   `ClipboardGate`'s, the pasteboard the app's), and a clipboard event never
///   makes the pump write anything to the transport: OSC 52 has no reply, and
///   read requests are not even reported by the engine.
///
/// A pump is single-use, like its transport. To reconnect, make a new
/// transport, a new engine and a new pump.
///
/// Nothing is logged: no terminal content, no input.
public final class TerminalSessionPump: Sendable {
    public struct Callbacks: Sendable {
        /// Every connection state change, in order. Called on a background task.
        public var onState: @Sendable (ConnectionState) -> Void
        /// The remote program set the title. Called on the feed task.
        public var onTitle: @Sendable (String) -> Void
        /// Output was fed to the engine after `wakeLatch` had been armed.
        /// Called on the feed task, at most once per `arm()`.
        public var onOutput: @Sendable () -> Void
        /// BEL. Called on the feed task.
        public var onBell: @Sendable () -> Void
        /// The remote program asks to set the clipboard (OSC 52). Called on the
        /// feed task. The payload is terminal content: never log it.
        public var onClipboardWrite: @Sendable (TerminalClipboardWrite) -> Void

        public init(
            onState: @escaping @Sendable (ConnectionState) -> Void = { _ in },
            onTitle: @escaping @Sendable (String) -> Void = { _ in },
            onOutput: @escaping @Sendable () -> Void = {},
            onBell: @escaping @Sendable () -> Void = {},
            onClipboardWrite: @escaping @Sendable (TerminalClipboardWrite) -> Void = { _ in }
        ) {
            self.onState = onState
            self.onTitle = onTitle
            self.onOutput = onOutput
            self.onBell = onBell
            self.onClipboardWrite = onClipboardWrite
        }
    }

    private enum WriteItem: Sendable {
        case bytes([UInt8])
        /// Send the latest pending size, if it differs from the last one sent.
        case resize
        case delay(Duration)
    }

    /// User input held back while it is unclear whether the connection still works (the app
    /// came back from suspension). See `holdInput`.
    private struct Hold {
        var items: [WriteItem] = []
        var bytes = 0
        /// Bytes typed before `acceptUntil`, in order: what may go to a new connection.
        var early: [UInt8] = []
        var firstTypedAt: ContinuousClock.Instant?
        var acceptUntil: ContinuousClock.Instant
        var late = 0
        var hadDelay = false
        var overflowed = false
    }

    private struct State {
        var connection = ConnectionState.idle
        var hold: Hold?
        var started = false
        var writerStarted = false
        /// The grid size the UI wants.
        var pendingSize: TerminalSize
        /// The size the remote side knows (the pty request, then each resize).
        var sentSize: TerminalSize
        /// The size being sent right now.
        var sizeInFlight: TerminalSize?
        /// The smallest size the engine had since the last size was sent and that the
        /// remote side never heard of. If the UI then returns to the sent size, nothing
        /// would be sent and nobody would repaint the screen the local resizes cut up.
        var detourSize: TerminalSize?
        /// When the last size was sent (`resizeSpacing`).
        var lastSizeSentAt: ContinuousClock.Instant?
    }

    public let engine: any TerminalEngine
    public let counters = ThroughputCounters()
    public let wakeLatch = WakeLatch()

    private let transport: any TerminalTransport
    private let callbacks: Callbacks
    private let state: Mutex<State>
    private let queue: AsyncStream<WriteItem>
    private let queueContinuation: AsyncStream<WriteItem>.Continuation

    /// - Parameter initialSize: the size the transport's pty request carries
    ///   (`SSHTerminalConfig.cols/rows`). If the UI reported another size by
    ///   the time the transport is connected, a resize is sent first.
    public init(
        engine: any TerminalEngine,
        transport: any TerminalTransport,
        initialSize: TerminalSize,
        callbacks: Callbacks = Callbacks()
    ) {
        self.engine = engine
        self.transport = transport
        self.callbacks = callbacks
        self.state = Mutex(State(pendingSize: initialSize, sentSize: initialSize))
        (self.queue, self.queueContinuation) = AsyncStream.makeStream(of: WriteItem.self)

        engine.setEventHandler { [weak self] event in
            self?.handle(event)
        }
    }

    deinit {
        queueContinuation.finish()
    }

    /// The last state reported by the transport.
    public var connectionState: ConnectionState {
        state.withLock { $0.connection }
    }

    // MARK: Lifecycle

    /// Starts the output and state loops and connects the transport. Returns
    /// immediately; progress arrives through `Callbacks.onState`. Calling it
    /// again does nothing.
    public func start() {
        let first = state.withLock { state -> Bool in
            if state.started { return false }
            state.started = true
            return true
        }
        guard first else { return }

        let transport = self.transport
        let engine = self.engine
        let counters = self.counters
        let latch = self.wakeLatch
        let onOutput = callbacks.onOutput

        // Parsing happens here, off the main thread. The task holds the
        // engine but not the pump.
        Task.detached(priority: .userInitiated) {
            for await chunk in transport.output {
                engine.feed(chunk)
                counters.addReceived(chunk.count)
                if latch.fire() { onOutput() }
            }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            for await transportState in transport.state {
                guard let self else { return }
                self.transportStateChanged(ConnectionState(transportState))
            }
        }

        Task.detached(priority: .userInitiated) {
            // A failure is also published on `transport.state`.
            try? await transport.connect()
        }
    }

    /// Closes the transport. The final state arrives through `onState`.
    public func close() async {
        await transport.close()
        queueContinuation.finish()
    }

    /// Checks whether the connection still answers (see `LivenessProbing`).
    /// `nil` when the transport has no such check; `false` when it is not
    /// connected or did not answer within `timeout`.
    public func probeLiveness(timeout: Duration) async -> Bool? {
        guard let probing = transport as? any LivenessProbing else { return nil }
        guard connectionState.isConnected else { return false }
        return await probing.probeLiveness(timeout: timeout)
    }

    private func transportStateChanged(_ new: ConnectionState) {
        let startWriter = state.withLock { state -> Bool in
            state.connection = new
            guard new == .connected, !state.writerStarted else { return false }
            state.writerStarted = true
            return true
        }
        if startWriter { self.startWriter() }
        if new.isTerminal { queueContinuation.finish() }
        callbacks.onState(new)
    }

    // MARK: Writing

    /// User input bytes (keyboard, key bar, wheel events). Dropped unless the
    /// transport is connected. Also returns a scrolled-back viewport to the
    /// live screen, as every terminal does on input.
    public func sendInput(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if hold(.bytes(bytes)) {
            engine.scrollViewportToBottom()
            return
        }
        guard connectionState.isConnected else { return }
        engine.scrollViewportToBottom()
        queueContinuation.yield(.bytes(bytes))
    }

    /// Puts the item into the input hold; `false` when there is none.
    private func hold(_ item: WriteItem) -> Bool {
        let now = ContinuousClock.now
        return state.withLock { state in
            guard var hold = state.hold else { return false }
            defer { state.hold = hold }
            switch item {
            case .bytes(let bytes):
                guard hold.bytes + bytes.count <= Self.holdCapacity else {
                    // Beyond what is worth keeping: later input is lost, so none of it may go to
                    // a new connection either (half a command is worse than none).
                    hold.overflowed = true
                    return true
                }
                hold.bytes += bytes.count
                hold.items.append(item)
                if now < hold.acceptUntil {
                    if hold.firstTypedAt == nil { hold.firstTypedAt = now }
                    hold.early += bytes
                } else {
                    hold.late += bytes.count
                }
            case .delay:
                hold.items.append(item)
                hold.hadDelay = true
            case .resize:
                return false
            }
            return true
        }
    }

    // MARK: Reconnect support

    /// What was typed while input was held (`holdInput`).
    public struct HeldInput: Equatable, Sendable {
        /// Bytes typed within the hold's acceptance window, in order.
        public var bytes: [UInt8]
        /// When the first of them was typed.
        public var firstTypedAt: ContinuousClock.Instant?
        /// Bytes typed after the acceptance window.
        public var lateBytes: Int
        /// Input contained a timed pause (a key bar macro) or did not fit: it cannot be
        /// replayed faithfully.
        public var isIncomplete: Bool
    }

    /// The most input a hold keeps (for the connection it was typed into).
    public static let holdCapacity = 64 * 1024

    /// From now on, user input (`sendInput`, `perform`) is held instead of being written, also
    /// when the transport is not connected: the app came back from suspension and it is not
    /// known yet whether this connection still works. Input typed within `acceptingFor`
    /// counts as typed for this screen (`HeldInput.bytes`); later input is only kept for this
    /// connection. Ended by `releaseHeldInput` (the connection works: write it all) or
    /// `takeHeldInput` (it does not). Engine replies are never held.
    public func holdInput(acceptingFor window: Duration) {
        let now = ContinuousClock.now
        state.withLock { state in
            guard state.hold == nil else { return }
            state.hold = Hold(acceptUntil: now + window)
        }
    }

    /// Input is being held.
    public var isHoldingInput: Bool { state.withLock { $0.hold != nil } }

    /// Ends the hold and writes what was held, in order, as if it had just been typed.
    public func releaseHeldInput() {
        state.withLock { state in
            defer { state.hold = nil }
            // Queued under the lock: input typed right after the hold ends cannot overtake it.
            guard let hold = state.hold, state.connection.isConnected else { return }
            for item in hold.items { queueContinuation.yield(item) }
        }
    }

    /// Ends the hold and returns what was typed, for another connection; nothing is written
    /// here. `nil` when there was no hold.
    public func takeHeldInput() -> HeldInput? {
        state.withLock { state -> HeldInput? in
            guard let hold = state.hold else { return nil }
            state.hold = nil
            return HeldInput(
                bytes: hold.early, firstTypedAt: hold.firstTypedAt, lateBytes: hold.late,
                isIncomplete: hold.hadDelay || hold.overflowed)
        }
    }

    /// The transport can sign in before the session is started (`PreparableTransport`).
    public var canPrepare: Bool { transport is any PreparableTransport }

    /// Opens and signs in the transport's connection without starting the remote session
    /// (no pty, no command). Call before `start()`, which then continues from there. `nil`
    /// when the transport cannot do that.
    public func prepare() async -> Result<Void, TransportError>? {
        guard let preparable = transport as? any PreparableTransport else { return nil }
        do {
            try await preparable.prepare()
            return .success(())
        } catch {
            return .failure((error as? TransportError) ?? .connectionLost(detail: nil))
        }
    }

    /// Waits until the engine has received the remote program's first screen: output came,
    /// then nothing for `quiet` (a full-screen program such as Zellij paints its first frame
    /// in one burst). Returns `false` when `limit` passed first. Polls the throughput
    /// counters; costs nothing on the output path.
    public func waitForFirstFrame(quiet: Duration, limit: Duration) async -> Bool {
        let start = ContinuousClock.now
        var lastBytes: UInt64 = 0
        var lastChange = start
        while ContinuousClock.now - start < limit {
            let bytes = counters.snapshot.bytesReceived
            let now = ContinuousClock.now
            if bytes != lastBytes {
                lastBytes = bytes
                lastChange = now
            } else if bytes > 0, now - lastChange >= quiet, !engine.isRenderHeld {
                return true
            }
            if Task.isCancelled || connectionState.isTerminal { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Performs the effects of an `InputController` call, in order: `.send`
    /// and `.delay` go to the write queue, `.scrollViewport` to the engine.
    /// Returns the effects the host has to handle itself (modifier state,
    /// paste, voice, session switching, the wheel hint), in order.
    @discardableResult
    public func perform(_ effects: [InputEffect]) -> [InputEffect] {
        var unhandled: [InputEffect] = []
        for effect in effects {
            switch effect {
            case .send(let bytes):
                sendInput(bytes)
            case .delay(let duration):
                if hold(.delay(duration)) { continue }
                if connectionState.isConnected { queueContinuation.yield(.delay(duration)) }
            case .scrollViewport(let rows):
                engine.scrollViewport(byRows: rows)
            default:
                unhandled.append(effect)
            }
        }
        return unhandled
    }

    /// Resizes the engine now and tells the remote side (in queue order, or on
    /// connect). Intermediate sizes that were not sent yet are skipped.
    /// Returns `false` when the engine rejected the size.
    @discardableResult
    public func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) -> Bool {
        do {
            try engine.resize(cols: cols, rows: rows, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx)
        } catch {
            return false
        }
        state.withLock {
            // The size given up here was never sent (and is not being sent): the engine made
            // a detour the remote side knows nothing of.
            let old = $0.pendingSize
            if old != $0.sentSize, old != $0.sizeInFlight {
                let smallest = $0.detourSize.map { $0.cols * $0.rows <= old.cols * old.rows } ?? false
                if !smallest { $0.detourSize = old }
            }
            $0.pendingSize = TerminalSize(cols: cols, rows: rows)
        }
        queueContinuation.yield(.resize)
        return true
    }

    private func handle(_ event: TerminalEvent) {
        switch event {
        case .ptyWrite(let bytes):
            // Never dropped: programs wait for these replies.
            if !bytes.isEmpty { queueContinuation.yield(.bytes(bytes)) }
        case .titleChanged(let title):
            callbacks.onTitle(title)
        case .bell:
            callbacks.onBell()
        case .clipboardWrite(let write):
            callbacks.onClipboardWrite(write)
        }
    }

    private func startWriter() {
        let transport = self.transport
        let queue = self.queue
        let counters = self.counters
        Task.detached(priority: .userInitiated) { [weak self] in
            // The size may have changed between the pty request and now.
            await self?.sendPendingSize()
            for await item in queue {
                switch item {
                case .bytes(let bytes):
                    // A failed write means the connection is going away; the
                    // state stream reports that.
                    if (try? await transport.write(Data(bytes))) != nil {
                        counters.addSent(bytes.count)
                    }
                case .resize:
                    await self?.sendPendingSize()
                case .delay(let duration):
                    try? await Task.sleep(for: duration)
                }
            }
        }
    }

    /// Sizes go out at least this far apart. A remote program (Zellij) that gets several
    /// sizes within a few tens of milliseconds may only look at the last: if that is the
    /// size it had before, it does not repaint, and the screen stays as the local resizes
    /// left it. Sizes that come faster are skipped, as before.
    public static let resizeSpacing = Duration.milliseconds(100)

    /// The next size to send: the size the UI wants if the remote side has another, or, when
    /// the UI came back to the sent size by way of sizes that were never sent, first the
    /// smallest of those (then, the next time round, the size itself). A remote program
    /// only repaints when its size changes, so it has to see the change the engine made.
    private func nextSizeToSend(_ state: inout State) -> TerminalSize? {
        if state.pendingSize != state.sentSize {
            state.detourSize = nil
            return state.pendingSize
        }
        guard let detour = state.detourSize else { return nil }
        state.detourSize = nil
        return detour == state.sentSize ? nil : detour
    }

    private func sendPendingSize() async {
        while true {
            // Keep the distance to the last size; what to send is decided after the wait.
            let wait = state.withLock { state -> Duration? in
                guard state.pendingSize != state.sentSize || state.detourSize != nil else { return nil }
                guard let last = state.lastSizeSentAt else { return .zero }
                return max(.zero, Self.resizeSpacing - (ContinuousClock.now - last))
            }
            guard let wait else { return }
            if wait > .zero { try? await Task.sleep(for: wait) }
            let next = state.withLock { state -> TerminalSize? in
                let next = nextSizeToSend(&state)
                state.sizeInFlight = next
                return next
            }
            guard let size = next else { return }
            let sent = (try? await transport.resize(cols: size.cols, rows: size.rows)) != nil
            state.withLock {
                $0.sizeInFlight = nil
                if sent {
                    $0.sentSize = size
                    $0.lastSizeSentAt = .now
                }
            }
            // Not connected: the size goes out with the pty request or after connecting.
            guard sent else { return }
        }
    }
}
