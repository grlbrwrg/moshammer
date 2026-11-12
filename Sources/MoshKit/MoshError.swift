import Foundation
import Transport

/// Typed Mosh failures. Never contains the session key or terminal content.
///
/// ``MoshTransport`` reports failures through the ``TerminalTransport`` contract as a
/// ``TransportError`` (see ``transportError``); the precise value is available as
/// ``MoshTransport/failure``.
public enum MoshError: Error, Sendable, Equatable {
    /// The SSH connection used for the bootstrap failed.
    case ssh(TransportError)
    /// `mosh-server` was not found on the remote host.
    case serverNotInstalled
    /// `mosh-server` refused to start because no UTF-8 locale is available.
    case serverLocaleNotUTF8
    /// `mosh-server` could not bind a UDP port (the port range is in use or not permitted).
    case serverPortUnavailable
    /// `mosh-server` failed for another reason. `detail` is the end of its error output.
    case bootstrapFailed(exitStatus: Int?, detail: String?)
    /// The command succeeded but printed no valid `MOSH CONNECT <port> <key>` line.
    case invalidServerReply
    /// The server's host name did not resolve to an address usable for UDP.
    case addressResolutionFailed(host: String)
    /// SSH worked, but the Mosh UDP port did not answer: fall back to SSH.
    case udpUnreachable(UDPUnreachableReason)
    /// An established session ended because the server's UDP port is closed
    /// (the server process is gone).
    case serverGone
    /// Nothing was heard from the server for the configured ``MoshOptions/silenceTimeout``.
    case silenceTimeout
    /// The snapshot is from an unknown version or has an invalid key or address.
    case invalidSnapshot
    /// The datagram sequence space of this session is used up. Start a new session.
    case sequenceExhausted
    /// The UDP socket could not be created.
    case socketFailure(detail: String)

    public enum UDPUnreachableReason: Sendable, Equatable {
        /// No answer within the time limit (packets are dropped: firewall, NAT, wrong network).
        case noResponse(afterSeconds: Int)
        /// The host answered that nothing listens on the port (ICMP port unreachable).
        case portUnreachable
    }

    /// `true` when plain SSH is likely to work although Mosh did not, so the app can fall back
    /// and say why.
    public var suggestsSSHFallback: Bool {
        switch self {
        case .serverNotInstalled, .serverLocaleNotUTF8, .serverPortUnavailable, .bootstrapFailed,
            .invalidServerReply, .udpUnreachable, .addressResolutionFailed, .socketFailure:
            return true
        case .ssh, .serverGone, .silenceTimeout, .invalidSnapshot, .sequenceExhausted:
            return false
        }
    }

    /// The closest ``TransportError`` for the ``TerminalTransport`` contract.
    public var transportError: TransportError {
        switch self {
        case .ssh(let error): return error
        case .serverNotInstalled, .serverLocaleNotUTF8, .serverPortUnavailable, .bootstrapFailed, .invalidServerReply:
            return .channelRequestRefused(request: "mosh-server")
        case .addressResolutionFailed(let host): return .dnsFailure(host: host)
        case .udpUnreachable(.portUnreachable): return .connectionRefused
        case .udpUnreachable(.noResponse): return .hostUnreachable(detail: "no answer on the Mosh UDP port")
        case .serverGone: return .connectionLost(detail: "the Mosh server is gone")
        case .silenceTimeout: return .connectionLost(detail: "the Mosh server stopped responding")
        case .invalidSnapshot: return .invalidConfiguration(detail: "the saved Mosh session is unusable")
        case .sequenceExhausted: return .protocolError(detail: "Mosh sequence numbers are used up")
        case .socketFailure(let detail): return .hostUnreachable(detail: detail)
        }
    }

    /// A short text for the UI.
    public var userMessage: String {
        switch self {
        case .ssh(let error): return error.userMessage
        case .serverNotInstalled: return "mosh-server is not installed on the host (or not on its PATH)."
        case .serverLocaleNotUTF8: return "mosh-server needs a UTF-8 locale, and the host offers none."
        case .serverPortUnavailable: return "mosh-server could not open a UDP port on the host."
        case .bootstrapFailed(_, let detail?): return "mosh-server failed to start: \(detail)"
        case .bootstrapFailed(_, nil): return "mosh-server failed to start."
        case .invalidServerReply: return "mosh-server did not report a port and key."
        case .addressResolutionFailed(let host): return "The host name “\(host)” could not be resolved."
        case .udpUnreachable(.noResponse(let seconds)):
            return "The Mosh UDP port did not answer within \(seconds) s. A firewall may block UDP."
        case .udpUnreachable(.portUnreachable): return "The Mosh UDP port is closed on the host."
        case .serverGone: return "The Mosh session ended: the server is gone."
        case .silenceTimeout: return "The Mosh server stopped responding."
        case .invalidSnapshot: return "The saved Mosh session cannot be resumed."
        case .sequenceExhausted: return "This Mosh session is used up. Start a new one."
        case .socketFailure(let detail): return "The UDP socket could not be opened (\(detail))."
        }
    }
}
