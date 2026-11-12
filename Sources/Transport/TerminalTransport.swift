import Foundation

/// A byte-stream connection to a remote terminal (docs/history/PLAN.md §2). SSH and Mosh both implement it.
///
/// A transport instance is single-use: after it reached `.disconnected` or `.failed`, create a
/// new one to reconnect.
public protocol TerminalTransport: Sendable {
    /// Bytes produced by the remote terminal, in order. Single consumer. Finishes when the
    /// transport is disconnected, failed or closed.
    var output: AsyncStream<Data> { get }

    /// State changes, starting with the first change away from `.idle`. Single consumer.
    /// Finishes after a terminal state (`.disconnected` or `.failed`).
    var state: AsyncStream<TransportState> { get }

    /// Connects and starts the remote terminal session. Returns once the state is `.connected`.
    /// Throws a ``TransportError``; the same error is also published as `.failed`.
    func connect() async throws

    /// Sends user input bytes. Returns when the bytes were handed to the network, which gives
    /// backpressure for large pastes.
    func write(_ data: Data) async throws

    /// Tells the remote side about a new terminal size, in character cells.
    func resize(cols: Int, rows: Int) async throws

    /// Closes the connection. Safe to call in any state and more than once.
    func close() async
}

/// A transport that can check on demand whether its connection is still alive.
///
/// A connection can die without the local side noticing: iOS suspends the app and the
/// server or a NAT drops the TCP connection, or the phone changes networks. A probe finds
/// out within `timeout` instead of waiting for the next regular keepalive.
public protocol LivenessProbing: Sendable {
    /// `true` when the remote side answered within `timeout`. `false` when it did not, or
    /// when the transport is not connected. Does not change the transport's state.
    func probeLiveness(timeout: Duration) async -> Bool
}

/// A transport that can open its connection and sign in without starting the remote session
/// (no pty, no shell, no startup command), and start the session later with `connect()`.
///
/// Used for a speculative reconnect after the app was suspended: the new connection is
/// prepared while the old one is probed, and thrown away (`close()`) if the old one turns
/// out to be alive, so that nothing ran on the server for it.
public protocol PreparableTransport: TerminalTransport {
    /// Connects and authenticates, then holds. Publishes `.connecting` and
    /// `.authenticating`, never `.connected`. Throws a ``TransportError``, which is also
    /// published as `.failed`.
    func prepare() async throws
}

/// The lifecycle of a ``TerminalTransport``.
public enum TransportState: Sendable, Equatable {
    case idle
    /// Resolving the host, opening the connection, key exchange and host key check.
    case connecting
    /// The host key was accepted; user authentication and session setup are running.
    case authenticating
    case connected
    /// The session ended after it had been connected.
    case disconnected(DisconnectReason)
    /// The session could not be established.
    case failed(TransportError)

    /// `true` for `.disconnected` and `.failed`.
    public var isTerminal: Bool {
        switch self {
        case .disconnected, .failed: return true
        case .idle, .connecting, .authenticating, .connected: return false
        }
    }
}

/// Why a connected session ended.
public enum DisconnectReason: Sendable, Equatable {
    /// `close()` was called.
    case closedByUser
    /// The remote program (shell or startup command) ended. `exitStatus` is `nil` when the
    /// server did not report one (for example when the program was killed by a signal).
    case remoteClosed(exitStatus: Int?)
    /// The network connection was lost or reset.
    case connectionLost(detail: String?)
    /// The server stopped answering keepalive requests.
    case keepaliveTimeout

    /// A short text for the UI.
    public var userMessage: String {
        switch self {
        case .closedByUser: return "Connection closed."
        case .remoteClosed(let status?): return "The remote session ended (exit status \(status))."
        case .remoteClosed(nil): return "The remote session ended."
        case .connectionLost(let detail?): return "Connection lost: \(detail)."
        case .connectionLost(nil): return "Connection lost."
        case .keepaliveTimeout: return "Connection lost: the server stopped responding."
        }
    }
}

/// Typed, user-presentable transport errors. Never contains credentials, key material or
/// terminal content.
public enum TransportError: Error, Sendable, Equatable {
    /// The host name could not be resolved.
    case dnsFailure(host: String)
    /// No route to the host or network down.
    case hostUnreachable(detail: String?)
    /// The host answered but nothing listens on the port.
    case connectionRefused
    /// A phase did not finish in time.
    case timeout(TimeoutPhase)
    /// The host is known, but it presented a different key. Never offer to override this in the
    /// connect flow: the user has to remove the stored key deliberately.
    case hostKeyMismatch(HostKeyMismatch)
    /// The host is not known yet and no trust decision was made (no decision handler is set).
    /// Show the fingerprint, let the user decide, then connect again.
    case hostKeyUnknown(SSHHostKey)
    /// The user declined to trust the presented host key.
    case hostKeyRejected(SSHHostKey)
    /// The known-hosts store could not be read or written.
    case knownHostsUnavailable(detail: String)
    /// The server rejected every configured authentication method.
    case authenticationFailed
    /// The local signer failed or was cancelled (for example Face ID was dismissed).
    case signingFailed(detail: String?)
    /// The configuration is unusable (for example a malformed public key or no auth methods).
    case invalidConfiguration(detail: String)
    /// The server refused to open a session channel.
    case channelOpenFailed(detail: String?)
    /// The server refused a channel request (`pty-req`, `shell`, `exec`).
    case channelRequestRefused(request: String)
    /// The channel or connection closed while an operation was running.
    case channelClosed
    /// The connection dropped.
    case connectionLost(detail: String?)
    /// The peer violated the SSH protocol, or no common algorithms exist.
    case protocolError(detail: String)
    /// The operation needs a connected transport.
    case notConnected
    /// `connect()` was called twice.
    case alreadyStarted
    /// The operation was cancelled (task cancellation or `close()`).
    case cancelled

    public enum TimeoutPhase: Sendable, Equatable {
        /// TCP connect, key exchange, up to the host key check.
        case connect
        /// User authentication and session setup.
        case authentication
        /// A one-shot command (``SSHExec``).
        case command
    }

    /// A short text for the UI.
    public var userMessage: String {
        switch self {
        case .dnsFailure(let host): return "The host name “\(host)” could not be resolved."
        case .hostUnreachable(let detail?): return "The host is unreachable (\(detail))."
        case .hostUnreachable(nil): return "The host is unreachable."
        case .connectionRefused: return "Connection refused: nothing is listening on that port."
        case .timeout(.connect): return "The connection timed out."
        case .timeout(.authentication): return "Signing in timed out."
        case .timeout(.command): return "The remote command timed out."
        case .hostKeyMismatch(let mismatch):
            return "HOST KEY MISMATCH for \(mismatch.host):\(mismatch.port). The server presented "
                + "\(mismatch.presented.fingerprintSHA256), which differs from the stored key. "
                + "The connection was refused."
        case .hostKeyUnknown(let key):
            return "Unknown host key \(key.fingerprintSHA256) (\(key.keyType)). It has to be confirmed first."
        case .hostKeyRejected: return "The host key was not trusted."
        case .knownHostsUnavailable(let detail): return "The known hosts could not be accessed (\(detail))."
        case .authenticationFailed: return "Authentication failed."
        case .signingFailed(let detail?): return "Signing with the key failed (\(detail))."
        case .signingFailed(nil): return "Signing with the key failed."
        case .invalidConfiguration(let detail): return "Invalid connection settings: \(detail)."
        case .channelOpenFailed(let detail?): return "The server refused to open a session (\(detail))."
        case .channelOpenFailed(nil): return "The server refused to open a session."
        case .channelRequestRefused(let request): return "The server refused the “\(request)” request."
        case .channelClosed: return "The session was closed."
        case .connectionLost(let detail?): return "Connection lost: \(detail)."
        case .connectionLost(nil): return "Connection lost."
        case .protocolError(let detail): return "SSH protocol error: \(detail)."
        case .notConnected: return "Not connected."
        case .alreadyStarted: return "This connection was already started."
        case .cancelled: return "Cancelled."
        }
    }
}

/// Details of a host key mismatch (the hard-fail case).
public struct HostKeyMismatch: Sendable, Equatable {
    public var host: String
    public var port: Int
    /// The key the server presented now.
    public var presented: SSHHostKey
    /// Fingerprints of the keys stored for this host and port.
    public var knownFingerprints: [String]

    public init(host: String, port: Int, presented: SSHHostKey, knownFingerprints: [String]) {
        self.host = host
        self.port = port
        self.presented = presented
        self.knownFingerprints = knownFingerprints
    }
}
