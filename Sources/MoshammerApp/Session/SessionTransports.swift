#if canImport(UIKit)
import Foundation
import KeyStore
import MoshKit
import MoshammerConfig
import Network
import SessionKit
import TerminalCore
import Transport

/// Passwords that were typed and accepted but not saved: kept in memory for the life of the
/// process, per profile, so reconnects (and further sessions of the profile) do not ask
/// again. Never written anywhere; gone when the app ends.
@MainActor
final class SessionSecrets {
    private var passwords: [String: String] = [:]

    func password(forProfileID id: String) -> String? { passwords[id] }
    func remember(_ password: String, forProfileID id: String) { passwords[id] = password }
    func forget(profileID id: String) { passwords[id] = nil }
}

/// Everything a transport needs for one connection attempt of a session.
struct SessionTransportRequest {
    var plan: ProfileConnectionPlan
    var size: TerminalSize
    var keyStore: any KeyStore
    /// Asked only when the server wants a password.
    var password: SSHPasswordProvider
    var hostKeyVerifier: any HostKeyVerifier
    /// The profile's `[profiles.mosh]` settings.
    var mosh = MoshSettings()
    /// The profile's `mosh.prediction`.
    var moshPrediction = MoshPredictionMode.adaptive
    /// The key of the session's Mosh snapshot in the Keychain (`MoshSnapshotStore`).
    var resumeKey: String?
    /// The session fell back to SSH and stays there until the user asks for Mosh again.
    var plainOnly = false
    /// An automatic reconnect (not a first connection or one the user asked for).
    var automatic = false
}

/// Builds the transport of one attempt for a profile's `transport` kind, and says how that
/// kind comes back after a suspension.
///
/// Mosh (M6, ADR 0011) is `MoshSessionTransportProvider`, registered by the session
/// manager for `.mosh` with `resumeStrategy = .resumeInPlace`.
@MainActor
protocol SessionTransportProvider {
    var resumeStrategy: ResumeStrategy { get }
    func makeTransport(_ request: SessionTransportRequest) async throws(ProfileConnectionError)
        -> any TerminalTransport
}

/// SSH: a new connection per attempt; the startup command re-attaches Zellij. `SSHTransport`
/// can sign in without starting its session, so a reconnect after a wake-up is prepared
/// while the old connection is probed (`SessionRuntime`, ADR 0010 change of 2026-11-11).
struct SSHSessionTransportProvider: SessionTransportProvider {
    let resumeStrategy = ResumeStrategy.reconnect
    /// TCP connect and key exchange of an automatic reconnect. A first connection keeps the
    /// default 15 s (a slow server should get its chance and say what is wrong); a reconnect
    /// that hangs (a SYN into a network that just went away) is better retried: the backoff
    /// starts at 1 s.
    static let reconnectTimeout = Duration.seconds(8)

    func makeTransport(_ request: SessionTransportRequest) async throws(ProfileConnectionError)
        -> any TerminalTransport
    {
        // Key first (if the profile has one), then the password as a fallback; see
        // `ProfileConnector`.
        var connection = try await ProfileConnector.connectionConfig(
            for: request.plan, keyStore: request.keyStore, password: request.password)
        if request.automatic { connection.connectTimeout = Self.reconnectTimeout }
        return SSHTransport(
            connection: connection,
            terminal: request.plan.terminalConfig(cols: request.size.cols, rows: request.size.rows),
            hostKeyVerifier: request.hostKeyVerifier)
    }
}

/// Mosh (ADR 0011): one `MoshSessionTransport` per attempt. It resumes the session from its
/// Keychain snapshot when there is one, else bootstraps `mosh-server` over SSH with the
/// profile's sign-in and the same host key rules, and falls back to SSH (same startup
/// command) when Mosh itself cannot work, saying why.
struct MoshSessionTransportProvider: SessionTransportProvider {
    let resumeStrategy = ResumeStrategy.resumeInPlace
    let snapshots: MoshSnapshotStore

    func makeTransport(_ request: SessionTransportRequest) async throws(ProfileConnectionError)
        -> any TerminalTransport
    {
        let connection = try await ProfileConnector.connectionConfig(
            for: request.plan, keyStore: request.keyStore, password: request.password)
        let terminal = request.plan.terminalConfig(cols: request.size.cols, rows: request.size.rows)
        if request.plainOnly {
            return SSHTransport(connection: connection, terminal: terminal, hostKeyVerifier: request.hostKeyVerifier)
        }
        return MoshSessionTransport(
            legs: .live(
                connection: connection,
                server: MoshSessionPolicy.serverConfig(settings: request.mosh, startup: request.plan.startupCommand),
                terminal: terminal, hostKeyVerifier: request.hostKeyVerifier,
                // 6 s for the first UDP answer (MoshKit's default is 8): on a network that
                // drops UDP this is how long the user waits before SSH takes over.
                options: MoshOptions(
                    udpConnectTimeout: .seconds(6), prediction: MoshSessionPolicy.prediction(request.moshPrediction))),
            resumesRemoteSession: request.plan.startupCommand != nil, snapshots: snapshots,
            snapshotKey: request.resumeKey)
    }
}

@MainActor
final class SessionTransportRegistry {
    private var providers: [TransportKind: any SessionTransportProvider] = [.ssh: SSHSessionTransportProvider()]

    func register(_ provider: any SessionTransportProvider, for kind: TransportKind) {
        providers[kind] = provider
    }

    func provider(for kind: TransportKind) -> (any SessionTransportProvider)? {
        providers[kind]
    }
}

/// `NWPathMonitor` behind `NetworkPathMonitoring`; the decisions are
/// `SessionKit.NetworkPathTracker`'s.
final class SystemPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    // The monitor is only touched from `start`/`stop`, which the session manager calls on
    // the main thread.
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.grlbrwrg.moshammer.path-monitor")

    func start(onChange: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        stop()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let interface: NetworkInterfaceKind =
                if path.usesInterfaceType(.wifi) {
                    .wifi
                } else if path.usesInterfaceType(.cellular) {
                    .cellular
                } else if path.usesInterfaceType(.wiredEthernet) {
                    .wired
                } else {
                    .other
                }
            // Interface names only (en0, pdp_ip0, utun4): enough to tell two paths apart.
            let signature =
                path.availableInterfaces.map(\.name).joined(separator: ",") + (path.isExpensive ? "+expensive" : "")
            onChange(
                NetworkPathSnapshot(
                    isSatisfied: path.status == .satisfied, interface: interface, signature: signature))
        }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}
#endif
