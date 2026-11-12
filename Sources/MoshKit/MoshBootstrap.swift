import Foundation
import Transport

/// Where a running `mosh-server` listens, and its session key. **Secret**: never log it.
public struct MoshEndpoint: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Host name or IP literal.
    public var host: String
    public var port: Int
    /// 16 bytes (AES-128).
    public var key: Data

    public init(host: String, port: Int, key: Data) {
        self.host = host
        self.port = port
        self.key = key
    }

    /// `key` as printed by `mosh-server` (22 base64 characters without padding).
    public init?(host: String, port: Int, base64Key: String) {
        guard let key = MoshBootstrap.decodeKey(base64Key) else { return nil }
        self.init(host: host, port: port, key: key)
    }

    public var description: String { "MoshEndpoint(host: \(self.host), port: \(self.port), key: <redacted>)" }
    public var debugDescription: String { self.description }
}

extension MoshEndpoint: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["description": self.description], displayStyle: .struct)
    }
}

/// The program `mosh-server` runs instead of the login shell.
public enum MoshStartupCommand: Sendable, Equatable {
    /// Executed directly (no shell): `argv[0]` is looked up on `PATH`.
    case argv([String])
    /// A shell command line, run by the user's login shell (`$SHELL -lc …`) so that
    /// `~/.profile` applies and tools in `~/.local/bin` are found.
    case shell(String)

    var arguments: [String] {
        switch self {
        case .argv(let argv): return argv
        case .shell(let command):
            // `sh -c script arg0`: inside the script, `$0` is the command line.
            return ["/bin/sh", "-c", "exec \"${SHELL:-/bin/sh}\" -lc \"$0\"", command]
        }
    }
}

/// How to start `mosh-server` over SSH.
public struct MoshServerConfig: Sendable, Equatable {
    /// The program name or path. Arguments are not allowed here.
    public var command: String
    /// Values for `-l LANG=…`, tried in order until `mosh-server` accepts one. `mosh-server`
    /// needs a UTF-8 locale that exists on the host.
    public var locales: [String]
    /// `-p low:high`. `nil` lets `mosh-server` choose (60001–60999).
    public var portRange: ClosedRange<Int>?
    /// `-c`: the number of colors of the client terminal.
    public var colors: Int
    public var startupCommand: MoshStartupCommand?
    /// Limit for one `mosh-server` invocation.
    public var timeout: Duration

    public init(
        command: String = "mosh-server",
        locales: [String] = ["C.UTF-8", "en_US.UTF-8"],
        portRange: ClosedRange<Int>? = nil,
        colors: Int = 256,
        startupCommand: MoshStartupCommand? = nil,
        timeout: Duration = .seconds(15)
    ) {
        self.command = command
        self.locales = locales
        self.portRange = portRange
        self.colors = colors
        self.startupCommand = startupCommand
        self.timeout = timeout
    }
}

/// Builds the `mosh-server` command line and parses its answer (rules B-1 … B-5).
public enum MoshBootstrap {
    /// What `mosh-server` reported, plus what the SSH session knows about its own addresses.
    public struct Reply: Sendable, Equatable {
        public var port: Int
        /// 16 bytes. **Secret.**
        public var key: Data
        /// The server's address as sshd saw it (third field of `SSH_CONNECTION`). Behind NAT
        /// or a port forward this is not the address the client connected to.
        public var serverAddress: String?
        /// The client's address as sshd saw it (first field of `SSH_CONNECTION`).
        public var clientAddress: String?
        /// The process id of the detached server, from its `[mosh-server detached, pid = N]`
        /// line on stderr (rule B-2). `nil` when the server did not print one.
        public var serverProcessID: Int?

        public init(
            port: Int, key: Data, serverAddress: String? = nil, clientAddress: String? = nil,
            serverProcessID: Int? = nil
        ) {
            self.port = port
            self.key = key
            self.serverAddress = serverAddress
            self.clientAddress = clientAddress
            self.serverProcessID = serverProcessID
        }
    }

    static let connectionMarker = "MOSHAMMER-SSH-CONNECTION"

    /// The command for one SSH `exec` request. Every argument is single-quoted, which sh,
    /// bash, zsh and fish all understand.
    public static func command(_ config: MoshServerConfig, locale: String) -> String {
        var words = [
            SSHShellQuoting.singleQuoted(config.command), "new", "-s", "-c", String(config.colors),
            "-l", SSHShellQuoting.singleQuoted("LANG=\(locale)"),
        ]
        if let range = config.portRange {
            words += ["-p", "\(range.lowerBound):\(range.upperBound)"]
        }
        if let startup = config.startupCommand, !startup.arguments.isEmpty {
            words.append("--")
            words += startup.arguments.map(SSHShellQuoting.singleQuoted)
        }
        // The echo tells us which address family the SSH connection used.
        return "echo \(self.connectionMarker) \"$SSH_CONNECTION\"; " + words.joined(separator: " ")
    }

    /// The same command, run by the user's login shell (for hosts where `mosh-server` is only
    /// on the login `PATH`).
    public static func loginShellCommand(_ config: MoshServerConfig, locale: String) -> String {
        SSHStartupCommand(self.command(config, locale: locale), runInLoginShell: true).execString
    }

    /// Finds `MOSH CONNECT <port> <key>` in the output of `mosh-server`. Anything else in the
    /// output (MOTD, shell start-up noise, the locale dump of a failed attempt) is ignored;
    /// when several lines match, the last one wins. Throws ``MoshError``.
    public static func parse(stdout: Data, stderr: Data, exitStatus: Int?) throws -> Reply {
        let text = String(decoding: stdout, as: UTF8.self)
        var found: (port: Int, key: Data)?
        var serverAddress: String?
        var clientAddress: String?
        // `isNewline` also matches "\r\n", which is a single Character.
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let words = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if words.count == 4, words[0] == "MOSH", words[1] == "CONNECT",
                words[2].allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(words[2]), (1...65535).contains(port),
                let key = self.decodeKey(String(words[3]))
            {
                found = (port, key)
            } else if words.count == 5, words[0] == self.connectionMarker {
                clientAddress = String(words[1])
                serverAddress = String(words[3])
            }
        }
        if let found {
            return Reply(
                port: found.port, key: found.key, serverAddress: serverAddress, clientAddress: clientAddress,
                serverProcessID: self.detachedProcessID(stderr: stderr))
        }

        let errors = String(decoding: stderr, as: UTF8.self)
        let lowered = errors.lowercased()
        // Order matters: the locale failure also prints "No such file or directory" (from
        // setlocale), and it exits with status 1.
        if lowered.contains("utf-8") && lowered.contains("locale") {
            throw MoshError.serverLocaleNotUTF8
        }
        if exitStatus == 127 || exitStatus == 126 || lowered.contains("command not found")
            || lowered.contains("unknown command")
        {
            throw MoshError.serverNotInstalled
        }
        if lowered.contains("bind:") || lowered.contains("failed binding") {
            throw MoshError.serverPortUnavailable
        }
        if exitStatus == 0 { throw MoshError.invalidServerReply }
        throw MoshError.bootstrapFailed(exitStatus: exitStatus, detail: self.excerpt(errors))
    }

    /// The pid in `[mosh-server detached, pid = 1234]` (printed on stderr; the last such
    /// line wins).
    static func detachedProcessID(stderr: Data) -> Int? {
        let marker = "mosh-server detached, pid = "
        var found: Int?
        for line in String(decoding: stderr, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: marker) else { continue }
            let digits = line[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
            if let pid = Int(digits), pid > 1 { found = pid }
        }
        return found
    }

    /// 22 base64 characters without padding, exactly 16 bytes.
    static func decodeKey(_ text: String) -> Data? {
        guard text.utf8.count == 22,
            text.utf8.allSatisfy({ byte in
                (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
                    || byte == 0x2b || byte == 0x2f
            }),
            let key = Data(base64Encoded: text + "=="), key.count == 16
        else { return nil }
        return key
    }

    /// The last line of error output, shortened, with anything that looks like a connect line
    /// removed (a key never belongs in an error message).
    static func excerpt(_ errors: String) -> String? {
        let lines = errors.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains("MOSH CONNECT") }
        guard let last = lines.last else { return nil }
        return String(last.prefix(200))
    }

    /// Picks the UDP target: the address the SSH connection most likely used.
    ///
    /// - `resolved`: the addresses of `host`, in resolver order (IP literals).
    /// - If sshd's own address is among them, the SSH connection went straight there: use it.
    /// - Otherwise prefer the address family the SSH connection used.
    static func chooseAddress(resolved: [String], reply: Reply) -> String? {
        if let server = reply.serverAddress, resolved.contains(server) { return server }
        if let client = reply.clientAddress {
            let wantsIPv6 = client.contains(":")
            if let match = resolved.first(where: { $0.contains(":") == wantsIPv6 }) { return match }
        }
        return resolved.first
    }

    /// Runs the bootstrap on an authenticated SSH connection. Does not close the connection.
    static func run(on connection: SSHConnection, config: MoshServerConfig) async throws -> Reply {
        let options = SSHExecOptions(maxOutputBytes: 256 * 1024, timeout: config.timeout)
        var lastError = MoshError.serverLocaleNotUTF8
        var useLoginShell = false
        var locales = config.locales.isEmpty ? ["C.UTF-8"] : config.locales
        while let locale = locales.first {
            let command =
                useLoginShell
                ? self.loginShellCommand(config, locale: locale) : self.command(config, locale: locale)
            let result: SSHExecResult
            do {
                result = try await connection.exec(command, options: options)
            } catch let error as TransportError {
                throw MoshError.ssh(error)
            }
            do {
                return try self.parse(stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitStatus)
            } catch MoshError.serverLocaleNotUTF8 {
                lastError = .serverLocaleNotUTF8
                locales.removeFirst()
            } catch MoshError.serverNotInstalled where !useLoginShell {
                // sshd runs commands in a non-login shell; try once with the login PATH.
                lastError = .serverNotInstalled
                useLoginShell = true
            }
        }
        throw lastError
    }
}
