import Transport

/// The connection state shown in the UI (status banner, Reconnect button).
/// A direct image of `TransportState`, with the texts the banner needs.
public enum ConnectionState: Equatable, Sendable {
    case idle
    case connecting
    case authenticating
    case connected
    case disconnected(DisconnectReason)
    case failed(TransportError)

    public init(_ state: TransportState) {
        switch state {
        case .idle: self = .idle
        case .connecting: self = .connecting
        case .authenticating: self = .authenticating
        case .connected: self = .connected
        case .disconnected(let reason): self = .disconnected(reason)
        case .failed(let error): self = .failed(error)
        }
    }

    /// `true` once the session is over; a new transport is needed to reconnect.
    public var isTerminal: Bool {
        switch self {
        case .disconnected, .failed: true
        case .idle, .connecting, .authenticating, .connected: false
        }
    }

    public var isConnected: Bool { self == .connected }

    /// A short text for the status banner. `nil` while connected (no banner).
    public var bannerText: String? {
        switch self {
        case .idle: "Not connected."
        case .connecting: "Connecting…"
        case .authenticating: "Authenticating…"
        case .connected: nil
        case .disconnected(let reason): reason.userMessage
        case .failed(let error): error.userMessage
        }
    }

    /// The host key mismatch details, when that is why the connection failed.
    /// The UI shows a blocking screen without an override.
    public var hostKeyMismatch: HostKeyMismatch? {
        if case .failed(.hostKeyMismatch(let mismatch)) = self { return mismatch }
        return nil
    }
}
