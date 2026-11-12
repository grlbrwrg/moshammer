import Foundation
import Transport

/// A terminal session over Mosh (SSP over UDP), with local echo prediction (ADR 0020).
///
/// Host output arrives on ``output`` as terminal escape bytes, like with SSH: every chunk
/// turns the previous screen into the next one, so feed all chunks, in order, into one
/// terminal emulator. Mosh synchronizes the *screen*, not the byte stream: intermediate
/// output may be skipped, and there is no server-side scrollback.
///
/// Differences from ``SSHTransport`` that the app has to know:
/// - ``close()`` ends the remote session (shutdown handshake). To keep it alive for a later
///   ``resume(from:cols:rows:options:)``, use ``detach()`` or just let the process die.
/// - The state stays `.connected` through outages; ``linkStatus`` says whether the server is
///   heard.
/// - After a network change call ``rebind()``.
/// - ``failure`` holds the precise ``MoshError`` behind a `.failed` or `.disconnected` state;
///   check ``MoshError/suggestsSSHFallback``.
///
/// Nothing is logged: no session key, no terminal bytes.
public final class MoshTransport: TerminalTransport {
    public let output: AsyncStream<Data>
    public let state: AsyncStream<TransportState>
    /// Contact changes while connected, starting with `.inContact`. Single consumer.
    /// Finishes with the session.
    public let linkStatus: AsyncStream<MoshLinkStatus>

    private enum Mode: Sendable {
        case bootstrap(SSHConnectionConfig, MoshServerConfig, any HostKeyVerifier)
        case direct(MoshEndpoint)
        case resume(MoshSessionSnapshot)
    }

    /// State shared with the session's callbacks (which must not keep the transport alive).
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var state: TransportState = .idle
        private var failure: MoshError?
        private var link: MoshLinkStatus?
        private var session: MoshSession?
        private var closeRequested = false
        private var bootstrapConnection: SSHConnection?
        private var serverProcessID: Int?
        private var prediction: MoshPrediction?

        /// Bounded: while `outputBacklogLimit` bytes wait for the consumer, the session
        /// takes no datagrams (see `MoshSession.Sinks.outputCongested`).
        let output: OutputQueue
        let stateContinuation: AsyncStream<TransportState>.Continuation
        let linkContinuation: AsyncStream<MoshLinkStatus>.Continuation

        init(
            output: OutputQueue,
            state: AsyncStream<TransportState>.Continuation,
            link: AsyncStream<MoshLinkStatus>.Continuation
        ) {
            self.output = output
            self.stateContinuation = state
            self.linkContinuation = link
        }

        var currentState: TransportState { self.lock.withLock { self.state } }
        var currentFailure: MoshError? { self.lock.withLock { self.failure } }
        var currentLink: MoshLinkStatus? { self.lock.withLock { self.link } }
        var currentSession: MoshSession? { self.lock.withLock { self.session } }
        var isCloseRequested: Bool { self.lock.withLock { self.closeRequested } }

        var currentServerProcessID: Int? { self.lock.withLock { self.serverProcessID } }
        func setServerProcessID(_ pid: Int?) { self.lock.withLock { self.serverProcessID = pid } }

        /// The mode set after the transport was made, if any.
        var currentPrediction: MoshPrediction? { self.lock.withLock { self.prediction } }
        func setPrediction(_ mode: MoshPrediction) { self.lock.withLock { self.prediction = mode } }

        func setSession(_ session: MoshSession) { self.lock.withLock { self.session = session } }
        func setBootstrapConnection(_ connection: SSHConnection?) {
            self.lock.withLock { self.bootstrapConnection = connection }
        }

        /// Marks the close request and returns what has to be closed.
        func requestClose() -> (session: MoshSession?, connection: SSHConnection?, state: TransportState) {
            self.lock.withLock {
                self.closeRequested = true
                return (self.session, self.bootstrapConnection, self.state)
            }
        }

        func setLink(_ status: MoshLinkStatus) {
            self.lock.withLock {
                guard self.link != status, !self.state.isTerminal else { return }
                self.link = status
                self.linkContinuation.yield(status)
            }
        }

        /// Publishes a state change. Terminal states are final. Returns whether it applied.
        @discardableResult
        func transition(to next: TransportState, failure: MoshError? = nil, onlyFrom: TransportState? = nil) -> Bool {
            self.lock.withLock {
                guard !self.state.isTerminal, self.state != next else { return false }
                if let onlyFrom, self.state != onlyFrom { return false }
                self.state = next
                if let failure { self.failure = failure }
                // Yielding under the lock keeps the published order equal to the transition order.
                self.stateContinuation.yield(next)
                if next.isTerminal {
                    self.stateContinuation.finish()
                    self.output.finish()
                    self.linkContinuation.finish()
                }
                return true
            }
        }

        func sessionEnded(_ end: MoshSession.End) {
            let wasConnected = self.currentState == .connected
            switch end {
            case .closedByUser, .detached:
                self.transition(to: wasConnected ? .disconnected(.closedByUser) : .failed(.cancelled))
            case .remoteClosed:
                self.transition(to: .disconnected(.remoteClosed(exitStatus: nil)))
            case .failed(let error):
                guard wasConnected else {
                    self.transition(to: .failed(error.transportError), failure: error)
                    return
                }
                let reason: DisconnectReason
                switch error {
                case .silenceTimeout: reason = .keepaliveTimeout
                case .serverGone: reason = .connectionLost(detail: "the Mosh server is gone")
                default: reason = .connectionLost(detail: error.userMessage)
                }
                self.transition(to: .disconnected(reason), failure: error)
            }
        }
    }

    private let mode: Mode
    private let cols: Int
    private let rows: Int
    private let options: MoshOptions
    private let shared: Shared

    // MARK: Init

    /// A new session: bootstraps `mosh-server` over SSH, then talks UDP.
    public convenience init(
        ssh: SSHConnectionConfig,
        server: MoshServerConfig = MoshServerConfig(),
        cols: Int = 80,
        rows: Int = 24,
        options: MoshOptions = MoshOptions(),
        hostKeyVerifier: any HostKeyVerifier
    ) {
        self.init(mode: .bootstrap(ssh, server, hostKeyVerifier), cols: cols, rows: rows, options: options)
    }

    /// A new session with a `mosh-server` that was started by other means.
    public convenience init(endpoint: MoshEndpoint, cols: Int = 80, rows: Int = 24, options: MoshOptions = MoshOptions()) {
        self.init(mode: .direct(endpoint), cols: cols, rows: rows, options: options)
    }

    /// Continues a session from a snapshot, for example after the app was killed. The snapshot
    /// may be stale. ``connect()`` returns when the server answered; the screen is repainted
    /// shortly after. Fails with ``MoshError/udpUnreachable(_:)`` when the server does not
    /// answer (it may be gone): start a new session then.
    public static func resume(
        from snapshot: MoshSessionSnapshot,
        cols: Int,
        rows: Int,
        options: MoshOptions = MoshOptions()
    ) -> MoshTransport {
        MoshTransport(mode: .resume(snapshot), cols: cols, rows: rows, options: options)
    }

    private init(mode: Mode, cols: Int, rows: Int, options: MoshOptions) {
        self.mode = mode
        self.cols = cols
        self.rows = rows
        self.options = options
        let queue = OutputQueue(highWatermark: max(1, options.outputBacklogLimit))
        let (state, stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
        let (link, linkContinuation) = AsyncStream.makeStream(of: MoshLinkStatus.self)
        self.output = queue.stream
        self.state = state
        self.linkStatus = link
        self.shared = Shared(output: queue, state: stateContinuation, link: linkContinuation)
    }

    deinit {
        // A dropped transport leaves the server session alive (it can be resumed).
        if let session = self.shared.currentSession {
            Task { _ = await session.detach() }
        }
        self.shared.transition(to: .failed(.cancelled), onlyFrom: .idle)
    }

    // MARK: State

    public var currentState: TransportState { self.shared.currentState }
    /// The precise reason behind a `.failed` state or a lost connection.
    public var failure: MoshError? { self.shared.currentFailure }
    /// The latest value of ``linkStatus``; `nil` before the session is connected.
    public var currentLinkStatus: MoshLinkStatus? { self.shared.currentLink }

    /// The process id of the `mosh-server` this transport started over SSH, when the server
    /// reported one; `nil` for resumed and direct sessions. Not a secret. Lets the app end a
    /// server whose UDP port turned out to be unreachable instead of leaving it to its own
    /// 60 s timeout.
    public var serverProcessID: Int? { self.shared.currentServerProcessID }

    /// Time since the last datagram from the server; `nil` when there is no session. Time
    /// during which the process was suspended does not count: after a wake-up this is the
    /// time since the wake-up until the server is heard.
    public func timeSinceLastContact() async -> Duration? {
        guard let session = self.shared.currentSession, self.currentState == .connected else { return nil }
        return await session.silence()
    }

    /// For tests and benchmarks: the session's counters (datagrams, pauses noticed, …).
    func statisticsForTesting() async -> MoshCore.Statistics? {
        await self.shared.currentSession?.statistics
    }

    /// For tests: the newest host state and our copy of its screen.
    func screenStatusForTesting() async -> MoshScreenStatus? {
        await self.shared.currentSession?.screenStatus
    }

    // MARK: TerminalTransport

    public func connect() async throws {
        guard self.shared.transition(to: .connecting, onlyFrom: .idle) else {
            throw TransportError.alreadyStarted
        }
        do {
            let session = try await self.makeSession()
            self.shared.setSession(session)
            // One that was set while the session was being made (the bootstrap takes a while).
            if let mode = self.shared.currentPrediction { await session.setPrediction(mode) }
            if self.shared.isCloseRequested {
                _ = await session.detach()
                throw MoshError.ssh(.cancelled)
            }
            try await session.start()
            self.shared.transition(to: .connected)
            if self.shared.currentState != .connected {
                // Closed or ended while connecting.
                throw self.shared.currentFailure ?? MoshError.ssh(.cancelled)
            }
        } catch {
            let failure = (error as? MoshError) ?? (error as? TransportError).map(MoshError.ssh) ?? .ssh(.cancelled)
            self.shared.transition(to: .failed(failure.transportError), failure: failure)
            throw failure.transportError
        }
    }

    public func write(_ data: Data) async throws {
        guard let session = self.shared.currentSession, self.currentState == .connected else {
            throw TransportError.notConnected
        }
        guard await session.write(Array(data)) else {
            throw self.currentState == .connected
                ? TransportError.protocolError(detail: "the Mosh input queue is full") : TransportError.notConnected
        }
    }

    public func resize(cols: Int, rows: Int) async throws {
        guard let session = self.shared.currentSession, self.currentState == .connected else {
            throw TransportError.notConnected
        }
        await session.resize(cols: cols, rows: rows)
    }

    /// Ends the remote session: tells `mosh-server` to shut down (which ends the remote shell)
    /// and waits up to ``MoshOptions/shutdownTimeout`` for its acknowledgement.
    public func close() async {
        let (session, connection, state) = self.shared.requestClose()
        if let session {
            await session.close()
        } else if let connection {
            await connection.close()
        }
        if state == .idle {
            self.shared.transition(to: .failed(.cancelled), onlyFrom: .idle)
        }
    }

    // MARK: Mosh specifics

    /// Changes how local echo prediction is used (``MoshOptions/prediction``), also while
    /// connected: guesses on screen are taken back at once when it is turned off. Before
    /// the session exists the value is kept and used when it starts.
    public func setPrediction(_ mode: MoshPrediction) async {
        self.shared.setPrediction(mode)
        await self.shared.currentSession?.setPrediction(mode)
    }

    /// Replaces the UDP socket and sends from the new one at once, something the server
    /// answers within a round trip (`docs/mosh.md`, "Waking up"). Call it when the network
    /// path changed (Wi-Fi to cellular, VPN up or down) and when the app returns to the
    /// foreground: the server then learns the new source address, and the screen is
    /// current again without waiting for the server's next heartbeat. Harmless when
    /// nothing changed. The transport also does this by itself when sending fails and
    /// when it notices that the process was suspended.
    public func rebind() async {
        await self.shared.currentSession?.rebind()
    }

    /// The data needed for ``resume(from:cols:rows:options:)``. **Contains the session key:**
    /// store it in the Keychain only. `nil` unless connected.
    ///
    /// Take one after connecting and whenever the app goes to the background. Taking one
    /// costs nothing on the wire.
    public func snapshot() async -> MoshSessionSnapshot? {
        guard self.currentState == .connected else { return nil }
        return await self.shared.currentSession?.snapshot()
    }

    /// Stops this transport without ending the remote session and returns a final snapshot.
    /// The state becomes `.disconnected(.closedByUser)`.
    @discardableResult
    public func detach() async -> MoshSessionSnapshot? {
        let (session, connection, _) = self.shared.requestClose()
        if session == nil, let connection { await connection.close() }
        return await session?.detach()
    }

    // MARK: Session setup

    private func makeSession() async throws -> MoshSession {
        let shared = self.shared
        let sinks = MoshSession.Sinks(
            output: { shared.output.push($0) },
            outputCongested: { shared.output.isCongested },
            linkStatus: { shared.setLink($0) },
            ended: { shared.sessionEnded($0) }
        )
        var coreConfig = MoshCore.Config()
        coreConfig.noContactThreshold = max(1000, self.options.noContactThreshold.milliseconds)
        coreConfig.shutdownTimeout = max(100, self.options.shutdownTimeout.milliseconds)
        coreConfig.prediction = self.shared.currentPrediction ?? self.options.prediction
        self.options.coreConfigForTesting?(&coreConfig)
        let cols = self.cols
        let rows = self.rows

        switch self.mode {
        case .bootstrap(let ssh, let server, let verifier):
            let endpoint = try await self.bootstrap(ssh: ssh, server: server, verifier: verifier)
            return try self.newSession(endpoint: endpoint, config: coreConfig, sinks: sinks)
        case .direct(let endpoint):
            let resolved = await Self.resolve(endpoint.host)
            guard let address = resolved.first else { throw MoshError.addressResolutionFailed(host: endpoint.host) }
            return try self.newSession(
                endpoint: MoshEndpoint(host: address, port: endpoint.port, key: endpoint.key),
                config: coreConfig,
                sinks: sinks
            )
        case .resume(let snapshot):
            guard AddressResolver.isIPLiteral(snapshot.host), (1...65535).contains(snapshot.port) else {
                throw MoshError.invalidSnapshot
            }
            let wallClock = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
            do {
                return try MoshSession(
                    makeCore: { now in
                        try MoshCore(
                            resuming: snapshot, cols: cols, rows: rows, config: coreConfig,
                            wallClockMilliseconds: wallClock, now: now)
                    },
                    host: snapshot.host,
                    port: snapshot.port,
                    key: Array(snapshot.key),
                    options: self.options,
                    sinks: sinks
                )
            } catch MoshCore.Failure.sequenceExhausted {
                throw MoshError.sequenceExhausted
            } catch {
                throw MoshError.invalidSnapshot
            }
        }
    }

    private func newSession(endpoint: MoshEndpoint, config: MoshCore.Config, sinks: MoshSession.Sinks) throws -> MoshSession {
        let cols = self.cols
        let rows = self.rows
        let key = Array(endpoint.key)
        do {
            return try MoshSession(
                makeCore: { now in try MoshCore(key: key, cols: cols, rows: rows, config: config, now: now) },
                host: endpoint.host,
                port: endpoint.port,
                key: key,
                options: self.options,
                sinks: sinks
            )
        } catch {
            throw MoshError.invalidServerReply
        }
    }

    /// SSH: connect, run `mosh-server`, disconnect. Returns the UDP target as an IP literal.
    private func bootstrap(
        ssh: SSHConnectionConfig,
        server: MoshServerConfig,
        verifier: any HostKeyVerifier
    ) async throws -> MoshEndpoint {
        var config = ssh
        config.keepaliveInterval = nil
        let shared = self.shared
        let connection: SSHConnection
        do {
            connection = try await SSHConnection.connect(config, hostKeyVerifier: verifier) { phase in
                if phase == .authenticating { shared.transition(to: .authenticating, onlyFrom: .connecting) }
            }
        } catch let error as TransportError {
            throw MoshError.ssh(error)
        }
        shared.setBootstrapConnection(connection)
        let reply: MoshBootstrap.Reply
        do {
            reply = try await MoshBootstrap.run(on: connection, config: server)
        } catch {
            shared.setBootstrapConnection(nil)
            await connection.close()
            throw shared.isCloseRequested ? MoshError.ssh(.cancelled) : error
        }
        shared.setServerProcessID(reply.serverProcessID)
        // The address SSH reached is where the server is: exact, also for a name with
        // several addresses and behind NAT.
        let reached = connection.remoteAddress.flatMap { AddressResolver.isIPLiteral($0) ? $0 : nil }
        shared.setBootstrapConnection(nil)
        await connection.close()

        if let reached {
            return MoshEndpoint(host: reached, port: reply.port, key: reply.key)
        }
        // The socket did not say: resolve again and pick the most likely address.
        let resolved = await Self.resolve(ssh.host)
        guard let address = MoshBootstrap.chooseAddress(resolved: resolved, reply: reply) else {
            throw MoshError.addressResolutionFailed(host: ssh.host)
        }
        return MoshEndpoint(host: address, port: reply.port, key: reply.key)
    }

    private static func resolve(_ host: String) async -> [String] {
        if AddressResolver.isIPLiteral(host) { return [host] }
        // getaddrinfo blocks: keep it off the caller's executor.
        return await Task.detached { AddressResolver.resolve(host) }.value
    }
}
