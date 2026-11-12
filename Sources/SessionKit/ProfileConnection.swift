import Foundation
import KeyStore
import MoshammerConfig
import Transport

/// How a profile signs in.
public enum ProfileAuthentication: Equatable, Sendable {
    /// `ssh_key` names a key in the key store.
    case key(SSHKeyID)
    /// No `ssh_key`: ask for the password (or use the saved one).
    case password
}

/// What a host profile means for an SSH connection. Pure; see `ProfileConnector` for the part
/// that needs the key store.
public struct ProfileConnectionPlan: Equatable, Sendable {
    public var profileID: String
    public var host: String
    public var port: Int
    public var user: String
    public var transport: TransportKind
    public var authentication: ProfileAuthentication
    /// `nil` = the login shell (`startup_command = ""`).
    public var startupCommand: SSHStartupCommand?

    public init(profile: Profile) {
        profileID = profile.id
        host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        port = profile.port
        user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        transport = profile.transport
        if let key = profile.sshKey, !key.isEmpty {
            authentication = .key(SSHKeyID(rawValue: key))
        } else {
            authentication = .password
        }
        let command = profile.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        startupCommand = command.isEmpty ? nil : SSHStartupCommand(command)
    }

    /// The same connection with another startup command, for one session only (a Zellij
    /// session chosen in the picker). The profile is not changed. Empty = plain shell.
    public func withStartupCommand(_ command: String) -> ProfileConnectionPlan {
        var plan = self
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        plan.startupCommand = trimmed.isEmpty ? nil : SSHStartupCommand(trimmed)
        return plan
    }

    /// `user@host:port`, for titles and banners.
    public var endpoint: String { "\(user)@\(host):\(port)" }

    /// The PTY session: `xterm-256color`, and `COLORTERM=truecolor` where sshd's `AcceptEnv`
    /// allows it (ignored otherwise).
    public func terminalConfig(cols: Int, rows: Int) -> SSHTerminalConfig {
        SSHTerminalConfig(
            term: "xterm-256color", cols: cols, rows: rows,
            environment: [SSHEnvironmentVariable(name: "COLORTERM", value: "truecolor")],
            startupCommand: startupCommand)
    }
}

public enum ProfileConnectionError: Error, Equatable, Sendable {
    /// The profile's `ssh_key` is not in the key store (deleted, or a hand-edited id).
    case keyNotFound(String)
    /// The key exists but cannot be used (Keychain or Secure Enclave failure).
    case keyUnusable(String)

    public var userMessage: String {
        switch self {
        case .keyNotFound:
            "The profile's SSH key is no longer in the key store. Edit the profile and choose another key."
        case .keyUnusable:
            "The profile's SSH key could not be loaded from the Keychain."
        }
    }
}

/// Builds the SSH connection settings of a profile.
///
/// Authentication order (Transport tries the methods in order and skips those the server does
/// not offer):
/// - Key profile: the key first, then the password provider as a fallback. The provider is
///   only called when the server refused the key and offers password authentication.
/// - Password profile: the password provider only.
///
/// A provider that returns `nil` (the user cancelled the prompt) skips the method, which ends
/// in `TransportError.authenticationFailed`.
public enum ProfileConnector {
    public static func authMethods(
        for plan: ProfileConnectionPlan, keyStore: any KeyStore, password: SSHPasswordProvider?
    ) async throws(ProfileConnectionError) -> [SSHAuthMethod] {
        var methods: [SSHAuthMethod] = []
        if case .key(let id) = plan.authentication {
            do {
                methods.append(.publicKey(SignerAuthenticator(try await keyStore.signer(for: id))))
            } catch KeyStoreError.keyNotFound {
                throw .keyNotFound(id.rawValue)
            } catch {
                throw .keyUnusable(id.rawValue)
            }
        }
        if let password { methods.append(.password(password)) }
        return methods
    }

    public static func connectionConfig(
        for plan: ProfileConnectionPlan, keyStore: any KeyStore, password: SSHPasswordProvider?
    ) async throws(ProfileConnectionError) -> SSHConnectionConfig {
        SSHConnectionConfig(
            host: plan.host, port: plan.port, user: plan.user,
            authMethods: try await authMethods(for: plan, keyStore: keyStore, password: password))
    }
}
