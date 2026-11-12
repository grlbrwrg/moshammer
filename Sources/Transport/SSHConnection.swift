import Dispatch
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

#if canImport(NIOTransportServices) && canImport(Network)
import Network
import NIOTransportServices
#endif

/// An authenticated SSH connection. It carries the terminal session of an ``SSHTransport``
/// and any number of one-shot commands (``exec(_:options:)``).
///
/// Security: nothing in this file logs. Errors carry no credentials, key material or payload.
public final class SSHConnection: Sendable {
    /// Progress while connecting.
    public enum Phase: Sendable, Equatable {
        /// The host key was accepted and user authentication starts.
        case authenticating
    }

    let channel: any Channel
    let context: ConnectionContext

    private init(channel: any Channel, context: ConnectionContext) {
        self.channel = channel
        self.context = context
    }

    deinit {
        // A connection that was dropped without `close()` must not stay open.
        self.channel.close(promise: nil)
    }

    /// Opens a TCP connection, runs key exchange, verifies the host key and authenticates.
    ///
    /// Throws ``TransportError``.
    public static func connect(
        _ config: SSHConnectionConfig,
        hostKeyVerifier: any HostKeyVerifier,
        onPhase: (@Sendable (Phase) -> Void)? = nil
    ) async throws -> SSHConnection {
        try await self.connect(config, hostKeyVerifier: hostKeyVerifier, onPhase: onPhase, onChannel: nil)
    }

    /// `onChannel` receives the TCP channel as soon as it exists, so that a caller can abort
    /// a handshake that waits for the user (host key or password prompt) by closing it.
    static func connect(
        _ config: SSHConnectionConfig,
        hostKeyVerifier: any HostKeyVerifier,
        onPhase: (@Sendable (Phase) -> Void)?,
        onChannel: (@Sendable (any Channel) -> Void)?
    ) async throws -> SSHConnection {
        guard !config.authMethods.isEmpty else {
            throw TransportError.invalidConfiguration(detail: "no authentication method")
        }
        let context = ConnectionContext(onPhase: onPhase)

        let initializer: @Sendable (any Channel) -> EventLoopFuture<Void> = { channel in
            // May run for several connection attempts (IPv6 and IPv4), so nothing is created
            // here that has to be completed later.
            channel.eventLoop.makeCompletedFuture {
                let client = SSHClientConfiguration(
                    userAuthDelegate: UserAuthDelegate(config: config, context: context, channel: channel),
                    serverAuthDelegate: HostKeyDelegate(
                        host: config.host,
                        port: config.port,
                        verifier: hostKeyVerifier,
                        context: context,
                        trace: config.trace
                    )
                )
                var role = client
                // OpenSSH's defaults: 32 KiB packets, so a 2 MiB receive window per channel.
                role.maximumPacketSize = 32768
                let ssh = NIOSSHHandler(
                    role: .client(role),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                let events = ConnectionHandler(
                    context: context,
                    connectTimeout: TimeAmount(config.connectTimeout)
                )
                try channel.pipeline.syncOperations.addHandlers([ssh, events])
            }
        }

        let channel: any Channel
        do {
            channel = try await Self.bootstrap(config: config, initializer: initializer)
        } catch {
            throw context.failure ?? ErrorMapping.connectError(error, host: config.host)
        }
        config.trace?(.tcpConnected)
        onChannel?(channel)

        do {
            try await channel.eventLoop.flatSubmit {
                do {
                    let handler = try channel.pipeline.syncOperations.handler(type: ConnectionHandler.self)
                    return handler.authenticationFuture(on: channel.eventLoop)
                } catch {
                    // The channel is already gone.
                    return channel.eventLoop.makeFailedFuture(
                        context.failure ?? TransportError.connectionLost(detail: "closed during the handshake")
                    )
                }
            }.get()
        } catch {
            channel.close(promise: nil)
            throw context.failure ?? ErrorMapping.sessionError(error)
        }

        config.trace?(.authenticated)
        let connection = SSHConnection(channel: channel, context: context)
        if let interval = config.keepaliveInterval {
            connection.startKeepalive(interval: TimeAmount(interval), maxMissed: max(1, config.keepaliveMaxMissed))
        }
        return connection
    }

    private static func bootstrap(
        config: SSHConnectionConfig,
        initializer: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>
    ) async throws -> any Channel {
        let timeout = TimeAmount(config.connectTimeout)
        #if canImport(NIOTransportServices) && canImport(Network)
        // Apple platforms: Network.framework (ADR 0005). Not compiled on Linux.
        return try await NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
            // Fail right away when there is no route instead of waiting for one.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .channelInitializer(initializer)
            .connect(host: config.host, port: config.port)
            .get()
        #else
        return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelInitializer(initializer)
            .connect(host: config.host, port: config.port)
            .get()
        #endif
    }

    /// `true` while the underlying connection is open.
    public var isActive: Bool { self.channel.isActive }

    /// The address the TCP connection reached, as an IP literal without port (for a host
    /// name: the one of its addresses that answered). `nil` when the socket does not know
    /// it. Mosh sends its UDP datagrams to this address.
    public var remoteAddress: String? { self.channel.remoteAddress?.ipAddress }

    /// Closes the connection and waits until it is closed.
    public func close() async {
        self.channel.close(promise: nil)
        try? await self.channel.closeFuture.get()
    }

    /// Completes when the connection is closed, for whatever reason.
    public func waitUntilClosed() async {
        try? await self.channel.closeFuture.get()
    }

    /// Why the connection ended, as far as known.
    var disconnectReason: DisconnectReason {
        if let reason = self.context.disconnect { return reason }
        if case .connectionLost(let detail)? = self.context.failure { return .connectionLost(detail: detail) }
        if let failure = self.context.failure { return .connectionLost(detail: failure.userMessage) }
        return .connectionLost(detail: nil)
    }

    // MARK: Keepalive

    private func startKeepalive(interval: TimeAmount, maxMissed: Int) {
        let channel = self.channel
        let context = self.context
        let unanswered = NIOLockedValueBox(0)
        let task = channel.eventLoop.scheduleRepeatedTask(initialDelay: interval, delay: interval) { task in
            guard channel.isActive else {
                task.cancel()
                return
            }
            let missed = unanswered.withLockedValue { $0 }
            if missed >= maxMissed {
                task.cancel()
                context.recordDisconnect(.keepaliveTimeout)
                channel.close(promise: nil)
                return
            }
            guard let ssh = try? channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
            unanswered.withLockedValue { $0 += 1 }
            let reply = channel.eventLoop.makePromise(of: Void.self)
            reply.futureResult.whenSuccess {
                unanswered.withLockedValue { $0 = 0 }
                context.countKeepaliveReply()
            }
            ssh.sendKeepAliveRequest(promise: reply)
        }
        channel.closeFuture.whenComplete { _ in task.cancel() }
    }

    // MARK: Liveness probe

    /// Asks the server for a sign of life now (one `keepalive@openssh.com` request) and waits
    /// up to `timeout` for the answer. `false` when the connection is closed, the request
    /// could not be sent, or no answer came in time. The connection itself is left alone:
    /// the caller decides what an unanswered probe means.
    ///
    /// Used after the app returns from suspension and after network changes, where a dead
    /// TCP connection would otherwise only be noticed after the regular keepalive interval.
    public func probe(timeout: Duration) async -> Bool {
        let channel = self.channel
        let context = self.context
        guard channel.isActive else { return false }
        let outcome = channel.eventLoop.makePromise(of: Bool.self)
        channel.eventLoop.execute {
            guard channel.isActive,
                let ssh = try? channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            else {
                outcome.succeed(false)
                return
            }
            let reply = channel.eventLoop.makePromise(of: Void.self)
            // Completing a promise twice is not allowed, so exactly one of the two paths does it.
            let done = NIOLockedValueBox(false)
            let finish: @Sendable (Bool) -> Void = { alive in
                let first = done.withLockedValue { value -> Bool in
                    if value { return false }
                    value = true
                    return true
                }
                if first { outcome.succeed(alive) }
            }
            let deadline = channel.eventLoop.scheduleTask(in: TimeAmount(timeout)) { finish(false) }
            reply.futureResult.whenComplete { result in
                deadline.cancel()
                if case .success = result {
                    context.countKeepaliveReply()
                    finish(true)
                } else {
                    finish(false)
                }
            }
            channel.closeFuture.whenComplete { _ in finish(false) }
            ssh.sendKeepAliveRequest(promise: reply)
        }
        return (try? await outcome.futureResult.get()) ?? false
    }

    // MARK: Sessions

    /// Opens a session channel on the event loop. See ``SessionControl`` for the result.
    func openSession(
        request: SessionRequest,
        sink: SessionSink,
        timeout: TimeAmount,
        timeoutCovers: SessionControl.TimeoutScope,
        timeoutError: TransportError
    ) -> (ready: EventLoopFuture<any Channel>, ended: EventLoopFuture<SessionEnd>) {
        let channel = self.channel
        let loop = channel.eventLoop
        let ready = loop.makePromise(of: (any Channel).self)
        let ended = loop.makePromise(of: SessionEnd.self)

        loop.execute {
            let control = SessionControl(ready: ready, ended: ended, scope: timeoutCovers)
            let bound = NIOLoopBound(control, eventLoop: loop)
            control.timeout = loop.scheduleTask(in: timeout) {
                bound.value.fail(timeoutError)
            }

            let ssh: NIOSSHHandler
            do {
                ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            } catch {
                control.fail(.notConnected)
                return
            }

            let opened = loop.makePromise(of: (any Channel).self)
            ssh.createChannel(opened, channelType: .session) { child, _ in
                // Manual reads: the handler asks for data only while the sink has room.
                child.setOption(ChannelOptions.autoRead, value: false).flatMapThrowing {
                    let control = bound.value
                    control.child = child
                    if control.failed {
                        throw TransportError.cancelled
                    }
                    let handler = SessionHandler(request: request, sink: sink, control: control)
                    try child.pipeline.syncOperations.addHandler(handler)
                }
            }
            opened.futureResult.whenFailure { error in
                let mapped: TransportError
                if let error = error as? TransportError {
                    mapped = error
                } else if let error = error as? NIOSSHError, error.type == .channelSetupRejected {
                    mapped = .channelOpenFailed(detail: nil)
                } else if channel.isActive {
                    mapped = .channelOpenFailed(detail: nil)
                } else {
                    mapped = .channelClosed
                }
                bound.value.fail(mapped)
            }
        }
        return (ready.futureResult, ended.futureResult)
    }
}

// MARK: - Shared connection context

/// State shared between the event loop and async callers. Lock-protected.
final class ConnectionContext: Sendable {
    enum Stage: Sendable {
        case keyExchange
        case hostKeyCheck
        case authentication
        case active
    }

    private struct State {
        var failure: TransportError?
        var disconnect: DisconnectReason?
        var stage: Stage = .keyExchange
        var authAttempts = 0
        var keepaliveReplies = 0
    }

    private let state = NIOLockedValueBox(State())
    private let onPhase: (@Sendable (SSHConnection.Phase) -> Void)?

    init(onPhase: (@Sendable (SSHConnection.Phase) -> Void)?) {
        self.onPhase = onPhase
    }

    var failure: TransportError? { self.state.withLockedValue { $0.failure } }
    var disconnect: DisconnectReason? { self.state.withLockedValue { $0.disconnect } }
    var stage: Stage { self.state.withLockedValue { $0.stage } }
    var authAttempts: Int { self.state.withLockedValue { $0.authAttempts } }

    /// The first recorded failure wins: it is the root cause.
    func recordFailure(_ error: TransportError) {
        self.state.withLockedValue { if $0.failure == nil { $0.failure = error } }
    }

    func recordDisconnect(_ reason: DisconnectReason) {
        self.state.withLockedValue { if $0.disconnect == nil { $0.disconnect = reason } }
    }

    func hostKeyPresented() {
        self.state.withLockedValue { if $0.stage == .keyExchange { $0.stage = .hostKeyCheck } }
    }

    /// Returns `true` the first time.
    func enterAuthentication() -> Bool {
        let first = self.state.withLockedValue { state -> Bool in
            guard state.stage == .keyExchange || state.stage == .hostKeyCheck else { return false }
            state.stage = .authentication
            return true
        }
        if first { self.onPhase?(.authenticating) }
        return first
    }

    func countAuthAttempt() {
        self.state.withLockedValue { $0.authAttempts += 1 }
    }

    func countKeepaliveReply() {
        self.state.withLockedValue { $0.keepaliveReplies += 1 }
    }

    /// How many keepalive requests the server answered (for tests).
    var keepaliveReplies: Int { self.state.withLockedValue { $0.keepaliveReplies } }

    func activate() {
        self.state.withLockedValue { $0.stage = .active }
    }
}

// MARK: - Error mapping

enum ErrorMapping {
    static func connectError(_ error: any Error, host: String) -> TransportError {
        if let error = error as? TransportError { return error }
        if let error = error as? NIOConnectionError {
            if let first = error.connectionErrors.first {
                return self.connectError(first.error, host: host)
            }
            if error.dnsAError != nil || error.dnsAAAAError != nil {
                return .dnsFailure(host: host)
            }
            return .hostUnreachable(detail: nil)
        }
        if let error = error as? ChannelError, case .connectTimeout = error {
            return .timeout(.connect)
        }
        if let error = error as? IOError {
            return self.posix(error.errnoCode)
        }
        #if canImport(NIOTransportServices) && canImport(Network)
        if let error = error as? NWError {
            switch error {
            case .posix(let code): return self.posix(code.rawValue)
            case .dns: return .dnsFailure(host: host)
            default: return .hostUnreachable(detail: nil)
            }
        }
        if error is NIOTSErrors.NoCurrentPath || error is NIOTSErrors.NoCurrentConnection {
            return .hostUnreachable(detail: "no network path")
        }
        #endif
        // getaddrinfo failures surface as a plain error on some platforms.
        return .hostUnreachable(detail: nil)
    }

    static func posix(_ code: CInt) -> TransportError {
        switch code {
        case ECONNREFUSED: return .connectionRefused
        case ETIMEDOUT: return .timeout(.connect)
        case ENETUNREACH: return .hostUnreachable(detail: "network unreachable")
        case EHOSTUNREACH: return .hostUnreachable(detail: "no route to host")
        case ENETDOWN: return .hostUnreachable(detail: "network down")
        case ECONNRESET: return .connectionLost(detail: "connection reset")
        case EPIPE: return .connectionLost(detail: "connection closed")
        default: return .hostUnreachable(detail: "error \(code)")
        }
    }

    /// Errors on an open connection.
    static func sessionError(_ error: any Error) -> TransportError {
        if let error = error as? TransportError { return error }
        if let error = error as? NIOSSHError {
            if error.type == .keyExchangeNegotiationFailure {
                return .protocolError(detail: "no common algorithms")
            }
            if error.type == .channelSetupRejected { return .channelOpenFailed(detail: nil) }
            if error.type == .tcpShutdown { return .connectionLost(detail: nil) }
            if error.type == .creatingChannelAfterClosure { return .channelClosed }
            return .protocolError(detail: String(describing: error.type))
        }
        if let error = error as? IOError {
            switch error.errnoCode {
            case ECONNRESET: return .connectionLost(detail: "connection reset")
            case EPIPE: return .connectionLost(detail: "connection closed")
            case ETIMEDOUT: return .connectionLost(detail: "timed out")
            default: return .connectionLost(detail: "error \(error.errnoCode)")
            }
        }
        if let error = error as? ChannelError {
            switch error {
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed:
                return .channelClosed
            default:
                return .connectionLost(detail: nil)
            }
        }
        return .connectionLost(detail: nil)
    }
}

extension TimeAmount {
    init(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        let nanos = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if nanos.overflow {
            self = .nanoseconds(seconds < 0 ? 0 : Int64.max)
        } else {
            self = .nanoseconds(max(0, nanos.partialValue &+ attoseconds / 1_000_000_000))
        }
    }

    var dispatchInterval: DispatchTimeInterval { .nanoseconds(Int(clamping: self.nanoseconds)) }
}

// MARK: - Connection-level handler

/// Sits behind `NIOSSHHandler` on the TCP channel: reports authentication, errors and timeouts.
private final class ConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private let context: ConnectionContext
    /// The outcome of authentication, once known.
    private var outcome: Result<Void, TransportError>?
    private var waiter: EventLoopPromise<Void>?
    private let connectTimeout: TimeAmount
    private var deadline: Scheduled<Void>?

    init(context: ConnectionContext, connectTimeout: TimeAmount) {
        self.context = context
        self.connectTimeout = connectTimeout
    }

    /// Completes when the user is authenticated, fails when the connection ends before that.
    func authenticationFuture(on loop: any EventLoop) -> EventLoopFuture<Void> {
        switch self.outcome {
        case .success?: return loop.makeSucceededFuture(())
        case .failure(let error)?: return loop.makeFailedFuture(error)
        case nil:
            let promise = self.waiter ?? loop.makePromise(of: Void.self)
            self.waiter = promise
            return promise.futureResult
        }
    }

    private func complete(_ outcome: Result<Void, TransportError>) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        self.waiter?.completeWith(outcome.mapError { $0 as any Error })
        self.waiter = nil
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { self.startDeadline(context: context) }
        // `NIOSSHHandler` does not forward `channelInactive`, so watch the close future.
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        context.channel.closeFuture.whenComplete { _ in bound.value.connectionClosed() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.deadline?.cancel()
    }

    func channelActive(context: ChannelHandlerContext) {
        self.startDeadline(context: context)
        context.fireChannelActive()
    }

    /// Limit for key exchange: from the TCP connect until the server presents its host key.
    private func startDeadline(context: ChannelHandlerContext) {
        guard self.deadline == nil else { return }
        let shared = self.context
        let channel = context.channel
        self.deadline = context.eventLoop.scheduleTask(in: self.connectTimeout) {
            if shared.stage == .keyExchange {
                shared.recordFailure(.timeout(.connect))
                channel.close(promise: nil)
            }
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            self.context.activate()
            self.deadline?.cancel()
            self.complete(.success(()))
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        self.context.recordFailure(ErrorMapping.sessionError(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.connectionClosed()
        context.fireChannelInactive()
    }

    private func connectionClosed() {
        self.deadline?.cancel()
        if self.outcome == nil {
            let shared = self.context
            let fallback: TransportError
            switch shared.stage {
            case .authentication where shared.authAttempts > 0:
                // The server hung up on us after an attempt (e.g. MaxAuthTries).
                fallback = .authenticationFailed
            default:
                fallback = .connectionLost(detail: "closed during the handshake")
            }
            self.complete(.failure(shared.failure ?? fallback))
        }
    }
}

// MARK: - Host key check

private struct HostKeyRejectedError: Error {}

private final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let host: String
    private let port: Int
    private let verifier: any HostKeyVerifier
    private let context: ConnectionContext
    private let trace: SSHConnectionTrace?

    init(
        host: String, port: Int, verifier: any HostKeyVerifier, context: ConnectionContext,
        trace: SSHConnectionTrace? = nil
    ) {
        self.host = host
        self.port = port
        self.verifier = verifier
        self.context = context
        self.trace = trace
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        self.context.hostKeyPresented()
        self.trace?(.hostKeyReceived)
        guard let key = SSHHostKey(openSSH: String(openSSHPublicKey: hostKey)) else {
            self.context.recordFailure(.protocolError(detail: "unreadable host key"))
            validationCompletePromise.fail(HostKeyRejectedError())
            return
        }
        let (host, port, verifier, context, trace) = (self.host, self.port, self.verifier, self.context, self.trace)
        Task {
            switch await verifier.verify(host: host, port: port, key: key) {
            case .accept:
                trace?(.hostKeyAccepted)
                validationCompletePromise.succeed(())
            case .reject(let rejection):
                let error: TransportError
                switch rejection {
                case .mismatch(let known):
                    error = .hostKeyMismatch(
                        HostKeyMismatch(host: host, port: port, presented: key, knownFingerprints: known)
                    )
                case .unknownHost: error = .hostKeyUnknown(key)
                case .declined: error = .hostKeyRejected(key)
                case .storeFailure(let detail): error = .knownHostsUnavailable(detail: detail)
                }
                context.recordFailure(error)
                validationCompletePromise.fail(HostKeyRejectedError())
            }
        }
    }
}

// MARK: - User authentication

private struct AuthMethodsExhaustedError: Error {}
private struct SigningFailedError: Error {}

/// Offers the configured methods in order. Lives on the channel's event loop.
private final class UserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let user: String
    private var remaining: [SSHAuthMethod]
    private let context: ConnectionContext
    private let channel: any Channel
    private let timeout: TimeAmount

    init(config: SSHConnectionConfig, context: ConnectionContext, channel: any Channel) {
        self.user = config.user
        self.remaining = config.authMethods
        self.context = context
        self.channel = channel
        self.timeout = TimeAmount(config.authenticationTimeout)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        if self.context.enterAuthentication() {
            let (context, channel) = (self.context, self.channel)
            let deadline = channel.eventLoop.scheduleTask(in: self.timeout) {
                if context.stage != .active {
                    context.recordFailure(.timeout(.authentication))
                    channel.close(promise: nil)
                }
            }
            channel.closeFuture.whenComplete { _ in deadline.cancel() }
        }

        while !self.remaining.isEmpty {
            switch self.remaining.removeFirst() {
            case .publicKey(let authenticator):
                guard availableMethods.contains(.publicKey) else { continue }
                let line = authenticator.publicKey.keyType + " " + authenticator.publicKey.blob.base64EncodedString()
                guard let publicKey = try? NIOSSHPublicKey(openSSHPublicKey: line) else {
                    self.context.recordFailure(.invalidConfiguration(detail: "unsupported or malformed public key"))
                    nextChallengePromise.fail(AuthMethodsExhaustedError())
                    return
                }
                let signer = SignerBridge(
                    publicKey: publicKey,
                    keyType: authenticator.publicKey.keyType,
                    authenticator: authenticator,
                    timeout: self.timeout,
                    context: self.context
                )
                self.context.countAuthAttempt()
                nextChallengePromise.succeed(
                    NIOSSHUserAuthenticationOffer(
                        username: self.user,
                        serviceName: "",
                        offer: .privateKey(.init(privateKey: NIOSSHPrivateKey(externalSigner: signer)))
                    )
                )
                return

            case .password(let provider):
                guard availableMethods.contains(.password) else { continue }
                let (user, context) = (self.user, self.context)
                let loop = nextChallengePromise.futureResult.eventLoop
                Task {
                    if let password = await provider.provide() {
                        context.countAuthAttempt()
                        nextChallengePromise.succeed(
                            NIOSSHUserAuthenticationOffer(
                                username: user,
                                serviceName: "",
                                offer: .password(.init(password: password))
                            )
                        )
                    } else {
                        // Skipped by the user: go on with the next method.
                        loop.execute {
                            self.nextAuthenticationType(
                                availableMethods: availableMethods,
                                nextChallengePromise: nextChallengePromise
                            )
                        }
                    }
                }
                return
            }
        }

        self.context.recordFailure(.authenticationFailed)
        nextChallengePromise.fail(AuthMethodsExhaustedError())
    }
}

/// Adapts the async ``SSHAuthenticator`` to the synchronous signer hook of the SSH library.
///
/// The hook runs on the connection's event loop and has to return the signature, so this
/// blocks that event loop thread until the authenticator answers (bounded by the
/// authentication timeout). Only this connection's handshake waits on it; other connections
/// that share the thread are delayed for the duration of the prompt. See ADR 0005.
private struct SignerBridge: NIOSSHExternalSigner {
    let publicKey: NIOSSHPublicKey
    let keyType: String
    let authenticator: any SSHAuthenticator
    let timeout: TimeAmount
    let context: ConnectionContext

    func sign(payload: ByteBuffer) throws -> ByteBuffer {
        let challenge = Data(payload.readableBytesView)
        let result = NIOLockedValueBox<Result<Data, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        let authenticator = self.authenticator
        let task = Task.detached {
            let outcome: Result<Data, any Error>
            do {
                outcome = .success(try await authenticator.sign(challenge))
            } catch {
                outcome = .failure(error)
            }
            result.withLockedValue { $0 = outcome }
            done.signal()
        }

        if done.wait(timeout: .now() + self.timeout.dispatchInterval) == .timedOut {
            task.cancel()
            self.context.recordFailure(.timeout(.authentication))
            throw SigningFailedError()
        }
        guard case .success(let signature)? = result.withLockedValue({ $0 }) else {
            self.context.recordFailure(.signingFailed(detail: nil))
            throw SigningFailedError()
        }
        let expectedLength: Int? =
            switch self.keyType {
            case SSHUserPublicKey.ed25519KeyType, SSHUserPublicKey.ecdsaP256KeyType: 64
            default: nil
            }
        if let expectedLength, signature.count != expectedLength {
            self.context.recordFailure(.signingFailed(detail: "unexpected signature length"))
            throw SigningFailedError()
        }
        return ByteBuffer(bytes: signature)
    }
}
