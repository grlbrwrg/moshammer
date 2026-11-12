import Transport

/// One line of `zellij list-sessions -n`.
public struct ZellijSession: Equatable, Sendable, Identifiable {
    public var name: String
    /// "13days 21h 57m 1s", as Zellij prints it.
    public var createdAgo: String?
    /// The session the command itself ran in (`(current)`). Never the case over an exec
    /// channel, but parsed.
    public var isCurrent: Bool
    /// The session's server is gone and attaching resurrects it from Zellij's cache
    /// (`(EXITED - attach to resurrect)`).
    public var isExited: Bool

    public var id: String { name }

    public init(name: String, createdAgo: String? = nil, isCurrent: Bool = false, isExited: Bool = false) {
        self.name = name
        self.createdAgo = createdAgo
        self.isCurrent = isCurrent
        self.isExited = isExited
    }

    /// "created 2h 5m ago", "exited · created 3days ago".
    public var subtitle: String {
        var parts: [String] = []
        if isExited { parts.append("exited") }
        if isCurrent { parts.append("current") }
        if let createdAgo { parts.append("created \(Self.shortAge(createdAgo)) ago") }
        return parts.joined(separator: " · ")
    }

    /// The two largest units of Zellij's age: "13days 21h 57m 1s" → "13days 21h".
    static func shortAge(_ age: String) -> String {
        age.split(separator: " ").prefix(2).joined(separator: " ")
    }
}

/// The result of listing a host's Zellij sessions.
public enum ZellijSessionListing: Equatable, Sendable {
    /// Zero or more sessions, in Zellij's order (oldest first).
    case sessions([ZellijSession])
    /// `zellij` is not installed, or not on the login shell's `PATH`.
    case zellijMissing
    /// The command failed for another reason. The message has no command output in it.
    case failed(String)
}

/// Listing, attaching to and creating Zellij sessions (PLAN M5).
///
/// Checked against **Zellij 0.45.1** (`zellij list-sessions --help`, and real output from
/// the docker test server and a desktop install):
/// ```
/// $ zellij list-sessions -n            # -n / --no-formatting: no colours
/// cap-y [Created 2s ago] (current)
/// cap-x [Created 1m 18s ago]␠
/// work [Created 13days 21h 57m 1s ago]␠
/// old [Created 2h 5m ago] (EXITED - attach to resurrect)
/// ```
/// (exit status 0), and with no sessions `No active zellij sessions found.` on stderr with
/// exit status 1.
public enum ZellijSessions {
    /// The command to run on an exec channel. Wrapped in a login shell like startup
    /// commands, because `zellij` often lives in `~/.cargo/bin` or `~/.local/bin`.
    public static let listCommand = SSHStartupCommand("zellij list-sessions -n").execString

    static let createdMarker = " [Created "
    static let noSessionsMarker = "No active zellij sessions found"

    /// Interprets the result of `listCommand`.
    public static func parse(stdout: String, stderr: String, exitStatus: Int?) -> ZellijSessionListing {
        let sessions = stdout.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
        if !sessions.isEmpty { return .sessions(sessions) }
        if stderr.contains(noSessionsMarker) || stdout.contains(noSessionsMarker) { return .sessions([]) }
        // 127: the shell did not find the command (sh, bash, zsh, fish). 126: not executable.
        if exitStatus == 127 || exitStatus == 126 { return .zellijMissing }
        let lowered = stderr.lowercased()
        if lowered.contains("zellij"), lowered.contains("not found") || lowered.contains("unknown command") {
            return .zellijMissing
        }
        if exitStatus == 0 { return .sessions([]) }
        return .failed(
            exitStatus.map { "Listing the Zellij sessions failed (exit status \($0))." }
                ?? "Listing the Zellij sessions failed.")
    }

    /// `name [Created <age> ago] <suffix>`. Lines without the marker (a login shell's
    /// greeting) are not sessions. Session names cannot contain `[Created ` themselves in
    /// any sane setup; the *last* marker is taken, so a name that does still parses.
    static func parseLine(_ line: String) -> ZellijSession? {
        guard let marker = line.range(of: createdMarker, options: .backwards) else { return nil }
        let name = String(line[..<marker.lowerBound])
        guard !name.isEmpty, let close = line[marker.upperBound...].firstIndex(of: "]") else { return nil }
        var age = String(line[marker.upperBound..<close])
        guard age.hasSuffix(" ago") else { return nil }
        age.removeLast(4)
        let suffix = line[line.index(after: close)...]
        return ZellijSession(
            name: name, createdAgo: age.isEmpty ? nil : age, isCurrent: suffix.contains("(current)"),
            isExited: suffix.contains("EXITED"))
    }

    // MARK: Names and commands

    public enum NameProblem: Error, Equatable, Sendable {
        case empty
        case controlCharacter
        case slash
        case leadingDash
        case tooLong

        public var userMessage: String {
            switch self {
            case .empty: "Enter a session name."
            case .controlCharacter: "The name must not contain control characters or line breaks."
            case .slash: "Zellij session names cannot contain “/”."
            case .leadingDash: "The name must not start with “-”."
            case .tooLong: "The name is too long (at most \(ZellijSessions.maxNameBytes) bytes)."
            }
        }
    }

    /// Zellij puts the name into a Unix socket path (107 bytes in all); with the usual
    /// `/tmp/zellij-<uid>/contract_version_1/` prefix about 70 bytes are left. 64 is safe.
    public static let maxNameBytes = 64

    /// Checks a session name typed by the user (or listed by Zellij) and returns it
    /// trimmed. Spaces and quotes are fine: the name is quoted for the shell. Refused:
    /// - control characters (C0, DEL, C1) and Unicode line/paragraph separators: they could
    ///   never be typed back, and a newline would end the command;
    /// - `/`: Zellij refuses it;
    /// - a leading `-`: Zellij would read it as an option (and with `--` it silently
    ///   creates a session with a random name);
    /// - names over `maxNameBytes`.
    public static func validateName(_ raw: String) -> Result<String, NameProblem> {
        let name = raw.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return .failure(.empty) }
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value) || value == 0x2028 || value == 0x2029 {
                return .failure(.controlCharacter)
            }
        }
        if name.contains("/") { return .failure(.slash) }
        if name.hasPrefix("-") { return .failure(.leadingDash) }
        if name.utf8.count > maxNameBytes { return .failure(.tooLong) }
        return .success(name)
    }

    /// `zellij attach '<name>'`: attaches to an existing session (resurrecting an exited
    /// one). The result is a startup command, which Transport wraps in a login shell,
    /// quoting it once more.
    public static func attachCommand(name: String) throws(NameProblem) -> String {
        "zellij attach " + SSHShellQuoting.singleQuoted(try validateName(name).get())
    }

    /// `zellij attach -c '<name>'`: attaches, creating the session when it does not exist.
    public static func attachOrCreateCommand(name: String) throws(NameProblem) -> String {
        "zellij attach -c " + SSHShellQuoting.singleQuoted(try validateName(name).get())
    }
}
