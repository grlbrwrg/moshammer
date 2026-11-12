import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// A terminal session over SSH: one connection, one PTY channel.
///
/// - Output is pulled by the consumer of ``output``; a slow consumer makes the transport stop
///   reading from the SSH channel (see `OutputBuffer`), so memory stays bounded.
/// - Nothing is logged: no credentials, no key material, no terminal bytes.
public final class SSHTransport: TerminalTransport, LivenessProbing, PreparableTransport {
    public let output: AsyncStream<Data>
    public let state: AsyncStream<TransportState>

    private struct Storage {
        var machine = TransportStateMachine()
        var connection: SSHConnection?
        var session: (any Channel)?
        /// The TCP channel while the handshake runs, so that `close()` can abort it.
        var handshake: (any Channel)?
        var closeRequested = false
        /// The handshake (TCP, key exchange, authentication), shared by `prepare` and `connect`.
        var establishing: Task<SSHConnection, any Error>?
        /// `connect()` was called: the session (pty and command) is requested once only.
        var sessionRequested = false
    }

    private let connectionConfig: SSHConnectionConfig
    private let terminalConfig: SSHTerminalConfig
    private let hostKeyVerifier: any HostKeyVerifier
    private let buffer: OutputBuffer
    private let stateContinuation: AsyncStream<TransportState>.Continuation
    private let storage = NIOLockedValueBox(Storage())

    public init(
        connection: SSHConnectionConfig,
        terminal: SSHTerminalConfig = SSHTerminalConfig(),
        hostKeyVerifier: any HostKeyVerifier
    ) {
        self.connectionConfig = connection
        self.terminalConfig = terminal
        self.hostKeyVerifier = hostKeyVerifier
        let buffer = OutputBuffer()
        self.buffer = buffer
        self.output = AsyncStream(unfolding: { await buffer.next() })
        (self.state, self.stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
    }

    deinit {
        let (connection, handshake) = self.storage.withLockedValue { ($0.connection, $0.handshake) }
        handshake?.close(promise: nil)
        connection?.channel.close(promise: nil)
        self.stateContinuation.finish()
        self.buffer.finish()
    }

    /// The current state.
    public var currentState: TransportState {
        self.storage.withLockedValue { $0.machine.state }
    }

    /// Moves the state machine and publishes the new state. Returns whether the state changed.
    @discardableResult
    private func transition(to next: TransportState) -> Bool {
        self.storage.withLockedValue { storage in
            guard storage.machine.transition(to: next) else { return false }
            // Yielding under the lock keeps the published order equal to the transition order.
            self.stateContinuation.yield(next)
            if next.isTerminal { self.stateContinuation.finish() }
            return true
        }
    }

    public func connect() async throws {
        let first = self.storage.withLockedValue { storage -> Bool in
            if storage.sessionRequested { return false }
            storage.sessionRequested = true
            return true
        }
        guard first else { throw TransportError.alreadyStarted }
        let connection = try await self.establishedConnection()
        do {
            let terminal = self.terminalConfig
            let request = SessionRequest(
                environment: terminal.environment,
                pty: .init(term: terminal.term, cols: terminal.cols, rows: terminal.rows),
                command: terminal.startupCommand?.execString
            )
            let session = connection.openSession(
                request: request,
                sink: .stream(self.buffer),
                timeout: TimeAmount(self.connectionConfig.connectTimeout),
                timeoutCovers: .setup,
                timeoutError: .timeout(.authentication)
            )
            let channel = try await session.ready.get()
            self.storage.withLockedValue { $0.session = channel }
            self.connectionConfig.trace?(.sessionReady)

            guard self.transition(to: .connected) else {
                throw TransportError.cancelled
            }
            session.ended.whenComplete { [weak self] result in
                self?.sessionEnded(exitStatus: (try? result.get())?.exitStatus, connection: connection)
            }
            connection.channel.closeFuture.whenComplete { [weak self] _ in
                self?.finish(.disconnected(connection.disconnectReason))
            }
        } catch {
            throw await self.fail(error)
        }
    }

    /// Opens the connection and signs in, without starting the remote session: no pty, no
    /// shell, no startup command. The first half of ``connect()``, which continues from
    /// here; ``close()`` ends it instead. Nothing runs on the server for this connection
    /// until `connect()` is called, so a connection prepared on speculation (a reconnect
    /// that may turn out to be unnecessary) can be thrown away without side effects.
    ///
    /// Publishes `.connecting` and `.authenticating` and stays there. Throws a
    /// ``TransportError``, which is also published as `.failed`. Calling it again, or
    /// while it runs, waits for the same handshake.
    public func prepare() async throws {
        _ = try await self.establishedConnection()
    }

    /// `true` once ``prepare()`` (or ``connect()``) signed in and the connection is still
    /// open, before the session was started.
    public var isPrepared: Bool {
        self.storage.withLockedValue { storage in
            guard case .authenticating = storage.machine.state else { return false }
            return storage.connection?.isActive ?? false
        }
    }

    /// The signed-in connection: the first caller runs the handshake, later ones wait for it.
    private func establishedConnection() async throws -> SSHConnection {
        let task = self.storage.withLockedValue { storage -> Task<SSHConnection, any Error> in
            if let task = storage.establishing { return task }
            let task = Task { [self] in try await self.establish() }
            storage.establishing = task
            return task
        }
        return try await task.value
    }

    private func establish() async throws -> SSHConnection {
        guard self.transition(to: .connecting) else { throw TransportError.alreadyStarted }
        do {
            let connection = try await SSHConnection.connect(
                self.connectionConfig,
                hostKeyVerifier: self.hostKeyVerifier,
                onPhase: { [weak self] phase in
                    if phase == .authenticating { self?.transition(to: .authenticating) }
                },
                onChannel: { [weak self] channel in
                    let closeRequested = self?.storage.withLockedValue { storage -> Bool in
                        storage.handshake = channel
                        return storage.closeRequested
                    }
                    if closeRequested ?? true { channel.close(promise: nil) }
                }
            )
            let closeRequested = self.storage.withLockedValue { storage -> Bool in
                storage.connection = connection
                storage.handshake = nil
                return storage.closeRequested
            }
            if closeRequested { throw TransportError.cancelled }
            // Publishes `.authenticating` also when the server needed no authentication
            // round (the phase callback did not fire).
            self.transition(to: .authenticating)
            return connection
        } catch {
            throw await self.fail(error)
        }
    }

    /// Maps an error of `connect`/`prepare`, publishes it as `.failed`, closes what is open.
    private func fail(_ error: any Error) async -> TransportError {
        var mapped = (error as? TransportError) ?? ErrorMapping.sessionError(error)
        let (connection, closeRequested) = self.storage.withLockedValue { ($0.connection, $0.closeRequested) }
        if closeRequested { mapped = .cancelled }
        self.finish(.failed(mapped))
        await connection?.close()
        return mapped
    }

    private func sessionEnded(exitStatus: Int?, connection: SSHConnection) {
        if connection.isActive {
            self.finish(.disconnected(.remoteClosed(exitStatus: exitStatus)))
            connection.channel.close(promise: nil)
        } else {
            // The channel went away because the connection did.
            self.finish(.disconnected(connection.disconnectReason))
        }
    }

    /// Enters a final state (the first one wins) and ends the output stream after the
    /// buffered bytes.
    private func finish(_ final: TransportState) {
        self.transition(to: final)
        self.buffer.finish()
    }

    public func write(_ data: Data) async throws {
        guard let channel = self.connectedSession() else { throw TransportError.notConnected }
        do {
            try await channel.writeAndFlush(ByteBuffer(bytes: data)).get()
        } catch {
            throw ErrorMapping.sessionError(error)
        }
    }

    public func resize(cols: Int, rows: Int) async throws {
        guard let channel = self.connectedSession() else { throw TransportError.notConnected }
        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        do {
            try await channel.triggerUserOutboundEvent(event).get()
        } catch {
            throw ErrorMapping.sessionError(error)
        }
    }

    private func connectedSession() -> (any Channel)? {
        self.storage.withLockedValue { storage in
            guard case .connected = storage.machine.state else { return nil }
            return storage.session
        }
    }

    /// Runs a one-shot command on this transport's connection (a separate exec channel).
    public func exec(_ command: String, options: SSHExecOptions = SSHExecOptions()) async throws -> SSHExecResult {
        let connection = self.storage.withLockedValue { storage -> SSHConnection? in
            guard case .connected = storage.machine.state else { return nil }
            return storage.connection
        }
        guard let connection else { throw TransportError.notConnected }
        return try await connection.exec(command, options: options)
    }

    /// One keepalive request with a deadline; see ``LivenessProbing``.
    public func probeLiveness(timeout: Duration) async -> Bool {
        let connection = self.storage.withLockedValue { storage -> SSHConnection? in
            guard case .connected = storage.machine.state else { return nil }
            return storage.connection
        }
        guard let connection else { return false }
        return await connection.probe(timeout: timeout)
    }

    public func close() async {
        let (connection, handshake, state) = self.storage.withLockedValue {
            storage -> (SSHConnection?, (any Channel)?, TransportState) in
            storage.closeRequested = true
            return (storage.connection, storage.handshake, storage.machine.state)
        }
        handshake?.close(promise: nil)
        switch state {
        case .idle, .connected:
            self.finish(.disconnected(.closedByUser))
        case .connecting, .authenticating:
            self.finish(.failed(.cancelled))
        case .disconnected, .failed:
            break
        }
        await connection?.close()
    }
}
