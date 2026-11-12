import Foundation

/// How to reach and authenticate to an SSH server.
public struct SSHConnectionConfig: Sendable {
    public var host: String
    public var port: Int
    public var user: String
    /// Tried in this order. Each public key method costs one signature (the SSH library does not
    /// probe first whether the server would accept the key), so put the most likely key first.
    public var authMethods: [SSHAuthMethod]
    /// Limit for TCP connect plus key exchange, up to the host key check.
    public var connectTimeout: Duration
    /// Limit for user authentication (including Face ID or password prompts) after the host key
    /// was accepted. The host key decision itself is not limited.
    public var authenticationTimeout: Duration
    /// Interval of `keepalive@openssh.com` requests on an established connection. `nil` disables them.
    public var keepaliveInterval: Duration?
    /// The connection counts as lost after this many keepalives in a row stayed unanswered.
    public var keepaliveMaxMissed: Int
    /// Told about the milestones of the connection attempt (measurements: the wake-latency
    /// benchmark). `nil` by default. Called on the event loop or a background task; must
    /// return at once. Carries nothing secret.
    public var trace: SSHConnectionTrace?

    public init(
        host: String,
        port: Int = 22,
        user: String,
        authMethods: [SSHAuthMethod],
        connectTimeout: Duration = .seconds(15),
        authenticationTimeout: Duration = .seconds(120),
        keepaliveInterval: Duration? = .seconds(30),
        keepaliveMaxMissed: Int = 3
    ) {
        self.host = host
        self.port = port
        self.user = user
        self.authMethods = authMethods
        self.connectTimeout = connectTimeout
        self.authenticationTimeout = authenticationTimeout
        self.keepaliveInterval = keepaliveInterval
        self.keepaliveMaxMissed = keepaliveMaxMissed
    }
}

/// A step of an SSH connection attempt, in the order they happen (see
/// `SSHConnectionConfig.trace`).
public enum SSHConnectionMilestone: Sendable, Equatable {
    /// The TCP connection is open.
    case tcpConnected
    /// The server's key exchange reply with its host key arrived.
    case hostKeyReceived
    /// The host key check passed.
    case hostKeyAccepted
    /// User authentication succeeded.
    case authenticated
    /// The session channel is open and its requests (pty, shell or command) were accepted
    /// (`SSHTransport` only).
    case sessionReady
}

public typealias SSHConnectionTrace = @Sendable (SSHConnectionMilestone) -> Void

/// An environment variable sent with an SSH `env` request.
public struct SSHEnvironmentVariable: Sendable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// A command to run instead of the login shell.
///
/// The command runs as the PTY session's command (an SSH `exec` request on the PTY channel,
/// like `ssh -t host command`), not typed into a shell. So the session ends when the command
/// ends (for example on `zellij` detach), nothing lands in the shell history, and there is no
/// race with shell start-up.
public struct SSHStartupCommand: Sendable, Equatable {
    public var command: String
    /// sshd runs `exec` commands with `$SHELL -c`, a non-login shell: `~/.profile` is not read,
    /// so tools in `~/.local/bin` or `~/.cargo/bin` (typical for zellij) may not be on `PATH`.
    /// When `true` (default), the command is wrapped as `exec $SHELL -lc '<command>'`.
    public var runInLoginShell: Bool

    public init(_ command: String, runInLoginShell: Bool = true) {
        self.command = command
        self.runInLoginShell = runInLoginShell
    }

    /// The string sent in the `exec` request.
    public var execString: String {
        guard self.runInLoginShell else { return self.command }
        return "exec $SHELL -lc " + SSHShellQuoting.singleQuoted(self.command)
    }
}

public enum SSHShellQuoting {
    /// Quotes `text` as one word for sh, bash, zsh and fish: `'…'` with `'` written as `'\''`.
    /// (fish also treats `\\` inside single quotes as an escape; avoid doubled backslashes there.)
    public static func singleQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The remote terminal session.
public struct SSHTerminalConfig: Sendable {
    /// The `TERM` value of the PTY request.
    public var term: String
    public var cols: Int
    public var rows: Int
    /// Sent as SSH `env` requests before the PTY request, without asking for a reply. Servers
    /// only apply names allowed by `AcceptEnv` (Debian, Ubuntu and Fedora allow `LANG` and
    /// `LC_*`) and silently ignore the rest. Empty by default: the server's own locale applies.
    /// To request UTF-8 explicitly, add `LANG` here (e.g. `C.UTF-8`).
    public var environment: [SSHEnvironmentVariable]
    /// `nil` starts the user's login shell.
    public var startupCommand: SSHStartupCommand?

    public init(
        term: String = "xterm-256color",
        cols: Int = 80,
        rows: Int = 24,
        environment: [SSHEnvironmentVariable] = [],
        startupCommand: SSHStartupCommand? = nil
    ) {
        self.term = term
        self.cols = cols
        self.rows = rows
        self.environment = environment
        self.startupCommand = startupCommand
    }
}
