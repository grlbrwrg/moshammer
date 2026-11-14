import Foundation
import Transport

/// A terminal pane of a Zellij session, as walking mode addresses it (ADR 0023).
public struct ZellijPane: Hashable, Sendable, Identifiable {
    /// Zellij's own id, `terminal_<n>`: what `paste` and `send-keys` take.
    public var id: String
    public var tabName: String
    /// The pane's title: set by the program in it (Claude Code writes the conversation's
    /// topic there), else the shell's.
    public var title: String
    /// The command the pane was started with; `nil` for a pane that began as a shell,
    /// whatever runs in it now.
    public var command: String?
    public var isFocused: Bool

    public init(id: String, tabName: String, title: String, command: String? = nil, isFocused: Bool = false) {
        self.id = id
        self.tabName = tabName
        self.title = title
        self.command = command
        self.isFocused = isFocused
    }
}

/// The result of listing a Zellij session's panes.
public enum ZellijPaneListing: Equatable, Sendable {
    /// The live terminal panes, in Zellij's order.
    case panes([ZellijPane])
    /// `zellij` is not installed, or not on the login shell's `PATH`.
    case zellijMissing
    /// This Zellij has no `list-panes` (older than 0.44): walking mode cannot work.
    case zellijTooOld
    /// The session does not exist (any more).
    case noSuchSession
    /// The command failed for another reason. The message has no command output in it.
    case failed(String)
}

/// The commands of walking mode's side channel: exec channels (no PTY) next to the
/// terminal connection, never keystrokes in it. That is what lets one connection follow
/// and answer several panes without changing which one is in front.
///
/// Checked against **Zellij 0.45.1** (`zellij action list-panes --help`, `zellij action
/// paste --help`, and a run against Claude Code 2.1 in a detached session). `list-panes`
/// and `--pane-id` came with 0.44.
public enum ZellijPaneCommands {
    /// Lists the panes of `session` as JSON.
    public static func list(session: String) -> String {
        wrap(["zellij", "--session", session, "action", "list-panes", "--all", "--json"])
    }

    /// A long-lived command that ends when the channel closes.
    ///
    /// Without a PTY, sshd only closes the command's pipes when the channel goes away; a
    /// command that has nothing new to print would stay on the host until its next write. So a helper reads standard input, which nothing is ever sent to, and
    /// ends the command at its end. The helper holds none of the output pipes, so the
    /// channel closes as usual when the command ends by itself.
    ///
    /// `sh`, because the login shell may be fish (`$!` is sh syntax); it inherits the
    /// login shell's `PATH`.
    static func tiedToInput(_ words: [String]) -> String {
        let command = words.map(SSHShellQuoting.singleQuoted).joined(separator: " ")
        // The input is kept on descriptor 3: sh gives a background job `/dev/null` as its
        // standard input, before any redirection of ours.
        let script = "exec 3<&0; " + command
            + " 3<&- & z=$!; (cat <&3 >/dev/null 2>&1; kill $z 2>/dev/null) 2>/dev/null & wait $z"
        return SSHStartupCommand("exec sh -c " + SSHShellQuoting.singleQuoted(script)).execString
    }

    /// Pastes `text` into `pane` (bracketed paste, where the program in it asked for that:
    /// line breaks stay text).
    ///
    /// `text` is quoted as one shell word. Control characters are removed first: none is
    /// wanted in dictated text, and a paste end marker in it would end the paste early.
    public static func paste(session: String, pane: String, text: String) -> String {
        wrap(["zellij", "--session", session, "action", "paste", "--pane-id", pane, "--", printable(text)])
    }

    /// Presses Enter in `pane`.
    public static func enter(session: String, pane: String) -> String {
        wrap(["zellij", "--session", session, "action", "send-keys", "--pane-id", pane, "Enter"])
    }

    /// Runs the words in a login shell, as `ZellijSessions.listCommand` does (`zellij` is
    /// often in `~/.cargo/bin` or `~/.local/bin`), each quoted as one word. `exec`, so
    /// that closing the channel reaches `zellij` itself and not a shell waiting for it.
    static func wrap(_ words: [String]) -> String {
        SSHStartupCommand("exec " + words.map(SSHShellQuoting.singleQuoted).joined(separator: " ")).execString
    }

    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.properties.generalCategory == .control ? " " : scalar
        }))
    }

    /// Interprets the result of `list(session:)`.
    public static func parseList(stdout: Data, stderr: String, exitStatus: Int?) -> ZellijPaneListing {
        if exitStatus == 127 || stderr.contains("command not found") || stderr.contains("Unknown command: zellij") {
            return .zellijMissing
        }
        guard exitStatus == 0 else {
            // clap's message for a subcommand or flag this version does not have.
            if stderr.contains("unrecognized subcommand") || stderr.contains("unexpected argument")
                || stderr.contains("wasn't recognized") || stderr.contains("Found argument") {
                return .zellijTooOld
            }
            if stderr.contains("not found") || stderr.contains("No active zellij sessions")
                || stderr.contains("There is no active session") {
                return .noSuchSession
            }
            return .failed("zellij list-panes failed" + (exitStatus.map { " (exit status \($0))" } ?? ""))
        }
        // Zellij 0.45.1 answers a session that does not exist with `Session 'x' not found.
        // The following sessions are active:` and exit status 0.
        let text = String(decoding: stdout.prefix(4096), as: UTF8.self)
        if stderr.contains("not found. The following") || text.contains("not found. The following") {
            return .noSuchSession
        }
        // A login shell may print a greeting before the JSON.
        guard let start = stdout.firstIndex(of: UInt8(ascii: "[")),
              let rows = try? JSONDecoder().decode([Row].self, from: stdout[start...])
        else { return .failed("zellij list-panes: unexpected output") }
        let panes = rows.compactMap { row -> ZellijPane? in
            guard !row.is_plugin, row.exited != true else { return nil }
            return ZellijPane(
                id: "terminal_\(row.id)",
                tabName: row.tab_name ?? "",
                title: row.title ?? "",
                command: row.terminal_command,
                isFocused: row.is_focused ?? false)
        }
        return .panes(panes)
    }

    private struct Row: Decodable {
        var id: Int
        var is_plugin: Bool
        var is_focused: Bool?
        var exited: Bool?
        var title: String?
        var terminal_command: String?
        var tab_name: String?
    }
}

/// Cuts a byte stream into lines. Chunks from an exec channel end anywhere, also inside
/// a UTF-8 sequence, so the cut is made on the bytes.
public struct LineSplitter: Sendable {
    /// A line longer than this is dropped whole (an agent's reply is a few kB; a tool
    /// call that writes a large file can be far more, and says nothing).
    public var maxLineBytes: Int
    private var pending = Data()
    private var dropping = false

    public init(maxLineBytes: Int = 4 * 1024 * 1024) {
        self.maxLineBytes = maxLineBytes
    }

    /// The lines completed by `chunk`, without their line break.
    public mutating func append(_ chunk: Data) -> [String] {
        var lines: [String] = []
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            let head = rest[..<newline]
            rest = rest[(newline + 1)...]
            if self.dropping {
                self.dropping = false
            } else if self.pending.count + head.count <= self.maxLineBytes {
                self.pending.append(head)
                if self.pending.last == UInt8(ascii: "\r") { self.pending.removeLast() }
                lines.append(String(decoding: self.pending, as: UTF8.self))
            }
            self.pending.removeAll(keepingCapacity: true)
        }
        if !self.dropping {
            if self.pending.count + rest.count > self.maxLineBytes {
                self.pending.removeAll()
                self.dropping = true
            } else {
                self.pending.append(rest)
            }
        }
        return lines
    }
}
