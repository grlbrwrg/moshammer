import MoshKit
import MoshammerConfig
import Transport

/// The decisions of a Mosh session that need no I/O (ADR 0011): what a profile means for
/// `mosh-server`, when to fall back to SSH and what to say, and what a failed resume means.
public enum MoshSessionPolicy {
    // MARK: Profile → mosh-server

    /// How to start `mosh-server` for a profile.
    ///
    /// - `locale`: the profile's first, then the usual UTF-8 ones (a host without the
    ///   profile's locale still gets a session).
    /// - `startup`: the session's startup command (the profile's, or the Zellij picker's
    ///   for one session); `nil` = login shell.
    /// The profile's `mosh.prediction` as MoshKit takes it.
    public static func prediction(_ mode: MoshPredictionMode) -> MoshPrediction {
        switch mode {
        case .adaptive: .adaptive
        case .always: .always
        case .never: .never
        }
    }

    public static func serverConfig(settings: MoshSettings, startup: SSHStartupCommand?) -> MoshServerConfig {
        var locales: [String] = []
        for locale in [settings.locale.trimmingCharacters(in: .whitespaces), "C.UTF-8", "en_US.UTF-8"]
        where !locale.isEmpty && !locales.contains(locale) {
            locales.append(locale)
        }
        let command = settings.serverCommand?.trimmingCharacters(in: .whitespaces) ?? ""
        var range: ClosedRange<Int>?
        if let ports = settings.udpPortRange, ports.first >= 1, ports.last <= 65535, ports.first <= ports.last {
            range = ports.first...ports.last
        }
        return MoshServerConfig(
            command: command.isEmpty ? "mosh-server" : command, locales: locales, portRange: range,
            startupCommand: startupCommand(startup))
    }

    /// The program `mosh-server` runs. It executes an argument vector without a shell, so
    /// the command line goes through `sh -c`, which hands it to the user's login shell:
    /// `~/.profile` applies and `zellij` in `~/.local/bin` is found, exactly like
    /// `SSHStartupCommand` over SSH. `COLORTERM=truecolor` is set as the SSH session
    /// requests it (mosh-server 1.4 passes 24-bit colour through; it sets `TERM` itself).
    ///
    /// Without a startup command the login shell is started the same way (`$SHELL -l`)
    /// rather than left to `mosh-server`, only to carry `COLORTERM`.
    public static func startupCommand(_ startup: SSHStartupCommand?) -> MoshStartupCommand {
        let environment = "export COLORTERM=truecolor; "
        guard let startup else {
            return .argv(["/bin/sh", "-c", environment + "exec \"${SHELL:-/bin/sh}\" -l"])
        }
        // `sh -c script arg0`: inside the script, `$0` is the command line.
        let shell = startup.runInLoginShell ? "exec \"${SHELL:-/bin/sh}\" -lc \"$0\"" : "exec /bin/sh -c \"$0\""
        return .argv(["/bin/sh", "-c", environment + shell, startup.command])
    }

    // MARK: SSH fallback (PLAN risk table: "UDP blocked → fall back to SSH, show why")

    /// The fallback for a failed Mosh bootstrap, or `nil` when the failure is not Mosh's
    /// (SSH itself failed: authentication, host key, network) or SSH would not help.
    public static func fallback(for error: MoshError) -> TransportFallback? {
        guard error.suggestsSSHFallback else { return nil }
        let notice: String
        switch error {
        case .udpUnreachable: notice = "Mosh unreachable (UDP blocked?) — using SSH"
        case .serverNotInstalled: notice = "mosh-server not found on the host — using SSH"
        case .serverLocaleNotUTF8: notice = "No UTF-8 locale for mosh-server — using SSH"
        case .serverPortUnavailable: notice = "mosh-server got no UDP port — using SSH"
        case .bootstrapFailed, .invalidServerReply: notice = "mosh-server did not start — using SSH"
        case .addressResolutionFailed, .socketFailure: notice = "Mosh could not open UDP — using SSH"
        case .ssh, .serverGone, .silenceTimeout, .invalidSnapshot, .sequenceExhausted: return nil
        }
        return TransportFallback(notice: notice, detail: error.userMessage)
    }

    /// Ends a `mosh-server` that was started but could not be reached over UDP, on the
    /// fallback's SSH connection. Only a process of that id that really is a mosh-server is
    /// signalled; anything else (no `ps`, the process gone, the id reused) does nothing,
    /// and the server then exits by itself after 60 s without a client.
    public static func strayServerKillCommand(processID: Int) -> String {
        "case \"$(ps -o comm= -p \(processID) 2>/dev/null)\" in *mosh-server*) kill \(processID);; esac; true"
    }

    // MARK: Resume

    public enum ResumeFailureAction: Equatable, Sendable {
        /// Bootstrap a new session (the startup command picks up where the old one was:
        /// Zellij). `snapshotIsDead`: forget the snapshot now; otherwise only once SSH
        /// showed that the host is reachable.
        case startNewSession(snapshotIsDead: Bool)
        /// The session's shell is gone with its server: report `RemoteSessionEnd.serverGone`.
        /// `afterHostCheck`: only if the host can be reached over SSH; when it cannot, the
        /// network is the problem and the snapshot is kept for the next attempt.
        case reportSessionGone(afterHostCheck: Bool)
        /// Stop (the attempt was cancelled).
        case stop
    }

    /// What to do when a resume from a stored snapshot failed.
    ///
    /// "No answer" is ambiguous: the server may be gone (behind NAT nothing says so), or
    /// this network may not carry UDP, or there may be no network at all. A session with a
    /// startup command simply tries a new bootstrap; one without (a plain shell that would
    /// be lost) is only declared over when SSH reaches the host.
    public static func afterFailedResume(_ error: MoshError, resumesRemoteSession: Bool) -> ResumeFailureAction {
        let certain: Bool
        switch error {
        case .ssh(.cancelled): return .stop
        case .udpUnreachable(.portUnreachable), .serverGone, .invalidSnapshot, .sequenceExhausted: certain = true
        default: certain = false
        }
        return resumesRemoteSession
            ? .startNewSession(snapshotIsDead: certain) : .reportSessionGone(afterHostCheck: !certain)
    }
}
