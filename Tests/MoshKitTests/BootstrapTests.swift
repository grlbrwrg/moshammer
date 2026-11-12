import Foundation
import Testing
import Transport

@testable import MoshKit

@Suite struct BootstrapTests {
    static let key = "4NeCCgvZFe2RnPgrcU1PQw"

    private func parse(_ stdout: String, stderr: String = "", exit: Int? = 0) throws -> MoshBootstrap.Reply {
        try MoshBootstrap.parse(stdout: Data(stdout.utf8), stderr: Data(stderr.utf8), exitStatus: exit)
    }

    @Test func parsesTheConnectLine() throws {
        let reply = try self.parse("\nMOSH CONNECT 60001 \(Self.key)\n")
        #expect(reply.port == 60001)
        #expect(reply.key == Data(base64Encoded: Self.key + "=="))
        #expect(reply.key.count == 16)
        #expect(reply.serverAddress == nil)
    }

    @Test func ignoresNoiseAroundTheLine() throws {
        let stdout = """
            Welcome to host! Last login: yesterday\r
            MOSH CONNECT is a great protocol
            MOSH CONNECT 99999 \(Self.key)
            MOSH CONNECT 60002 tooshort
            MOSH CONNECT 60002 \(Self.key)extra
            MOSHAMMER-SSH-CONNECTION 192.0.2.7 51234 198.51.100.9 22
            LANG=C
            LC_ALL=
              MOSH CONNECT 61005 \(Self.key)  \r
            trailing motd
            """
        let reply = try self.parse(stdout, stderr: "mosh-server (mosh 1.4.0)\n[mosh-server detached, pid = 7]\n")
        #expect(reply.port == 61005)
        #expect(reply.clientAddress == "192.0.2.7")
        #expect(reply.serverAddress == "198.51.100.9")
        #expect(reply.serverProcessID == 7)
    }

    @Test func readsTheDetachedServersProcessID() throws {
        let line = "MOSH CONNECT 60001 \(Self.key)\n"
        #expect(try self.parse(line).serverProcessID == nil)
        #expect(try self.parse(line, stderr: "[mosh-server detached, pid = 41872]\r\n").serverProcessID == 41872)
        // Not a number, or a pid nobody may signal: ignored.
        #expect(try self.parse(line, stderr: "[mosh-server detached, pid = x]\n").serverProcessID == nil)
        #expect(try self.parse(line, stderr: "[mosh-server detached, pid = 1]\n").serverProcessID == nil)
        #expect(try self.parse(line, stderr: "pid = 99\n").serverProcessID == nil)
    }

    @Test func lastValidLineWins() throws {
        let other = "AAAAAAAAAAAAAAAAAAAAAA"
        let reply = try self.parse("MOSH CONNECT 60001 \(other)\nMOSH CONNECT 60002 \(Self.key)\n")
        #expect(reply.port == 60002)
        #expect(reply.key == Data(base64Encoded: Self.key + "=="))
    }

    @Test func rejectsMalformedLines() {
        for line in [
            "MOSH CONNECT 0 \(Self.key)", "MOSH CONNECT 65536 \(Self.key)", "MOSH CONNECT -1 \(Self.key)",
            "MOSH CONNECT 60001 \(Self.key.dropLast())=", "MOSH CONNECT 60001 \(Self.key.dropLast())*",
            "mosh connect 60001 \(Self.key)", "MOSH CONNECT 60001", "MOSH CONNECT 6000١ \(Self.key)", "",
        ] {
            #expect(throws: MoshError.invalidServerReply, "\(line)") { try self.parse(line) }
        }
    }

    /// Error texts as printed by stock mosh-server 1.4.0 and bash in the test container.
    @Test func typedErrors() {
        #expect(throws: MoshError.serverNotInstalled) {
            try self.parse("", stderr: "bash: line 1: mosh-server: command not found\n", exit: 127)
        }
        #expect(throws: MoshError.serverNotInstalled) { try self.parse("", stderr: "zsh:1: no such thing", exit: 127) }
        #expect(throws: MoshError.serverLocaleNotUTF8) {
            try self.parse(
                "LANG=C\nLC_CTYPE=\"C\"\nLC_ALL=\n",
                stderr: "mosh-server needs a UTF-8 native locale to run.\n\nUnfortunately, the local environment (LC_ALL=C) "
                    + "specifies\nthe character set \"US-ASCII\",\n",
                exit: 1)
        }
        #expect(throws: MoshError.serverPortUnavailable) {
            try self.parse(
                "", stderr: "Failed binding to 0.0.0.0:61001\nError binding to any interface: bind: Address already in use\n",
                exit: 1)
        }
        #expect(throws: MoshError.bootstrapFailed(exitStatus: 3, detail: "something else broke")) {
            try self.parse("", stderr: "first line\nsomething else broke\n\n", exit: 3)
        }
        #expect(throws: MoshError.bootstrapFailed(exitStatus: nil, detail: nil)) { try self.parse("", exit: nil) }
        #expect(throws: MoshError.invalidServerReply) { try self.parse("hello\n", exit: 0) }
    }

    @Test func errorDetailNeverContainsAKey() {
        let excerpt = MoshBootstrap.excerpt("boom\nMOSH CONNECT 60001 \(Self.key)\n")
        #expect(excerpt == "boom")
        #expect(MoshBootstrap.excerpt(String(repeating: "x", count: 500))?.count == 200)
    }

    @Test func commandLine() {
        var config = MoshServerConfig(portRange: 61001...61011)
        #expect(
            MoshBootstrap.command(config, locale: "C.UTF-8")
                == "echo MOSHAMMER-SSH-CONNECTION \"$SSH_CONNECTION\"; 'mosh-server' new -s -c 256 -l 'LANG=C.UTF-8' -p 61001:61011"
        )
        config.portRange = nil
        config.startupCommand = .argv(["zellij", "attach", "-c", "it's mine"])
        #expect(
            MoshBootstrap.command(config, locale: "de_DE.UTF-8")
                == "echo MOSHAMMER-SSH-CONNECTION \"$SSH_CONNECTION\"; 'mosh-server' new -s -c 256 -l 'LANG=de_DE.UTF-8' "
                + "-- 'zellij' 'attach' '-c' 'it'\\''s mine'"
        )
        config.startupCommand = .shell("zellij attach -c main")
        #expect(
            MoshBootstrap.command(config, locale: "C.UTF-8").hasSuffix(
                "-- '/bin/sh' '-c' 'exec \"${SHELL:-/bin/sh}\" -lc \"$0\"' 'zellij attach -c main'"))
        #expect(MoshBootstrap.loginShellCommand(config, locale: "C.UTF-8").hasPrefix("exec $SHELL -lc 'echo MOSHAMMER"))
    }

    @Test func choosesTheAddressTheSSHConnectionUsed() {
        func reply(client: String?, server: String?) -> MoshBootstrap.Reply {
            MoshBootstrap.Reply(port: 1, key: Data(count: 16), serverAddress: server, clientAddress: client)
        }
        let both = ["2001:db8::5", "192.0.2.5"]
        // sshd's own address is one of the resolved ones: no NAT, use exactly that.
        #expect(MoshBootstrap.chooseAddress(resolved: both, reply: reply(client: "192.0.2.99", server: "192.0.2.5")) == "192.0.2.5")
        // NAT or port forward: at least keep the address family of the SSH connection.
        #expect(MoshBootstrap.chooseAddress(resolved: both, reply: reply(client: "10.0.0.2", server: "10.0.0.1")) == "192.0.2.5")
        #expect(MoshBootstrap.chooseAddress(resolved: both, reply: reply(client: "fd00::2", server: "fd00::1")) == "2001:db8::5")
        #expect(MoshBootstrap.chooseAddress(resolved: both, reply: reply(client: nil, server: nil)) == "2001:db8::5")
        #expect(MoshBootstrap.chooseAddress(resolved: ["192.0.2.5"], reply: reply(client: "fd00::2", server: "fd00::1")) == "192.0.2.5")
        #expect(MoshBootstrap.chooseAddress(resolved: [], reply: reply(client: nil, server: nil)) == nil)
    }

    @Test func resolverHandlesLiterals() {
        #expect(AddressResolver.isIPLiteral("127.0.0.1"))
        #expect(AddressResolver.isIPLiteral("::1"))
        #expect(!AddressResolver.isIPLiteral("localhost"))
        #expect(!AddressResolver.isIPLiteral("999.1.1.1"))
        #expect(AddressResolver.resolve("192.0.2.1") == ["192.0.2.1"])
        #expect(AddressResolver.resolve("localhost").contains { $0 == "127.0.0.1" || $0 == "::1" })
        #expect(AddressResolver.resolve("no-such-host.invalid").isEmpty)
    }

    @Test func secretsAreRedactedInDescriptions() throws {
        let endpoint = try #require(MoshEndpoint(host: "192.0.2.1", port: 60001, base64Key: Self.key))
        let keyBase64 = endpoint.key.base64EncodedString()
        let snapshot = MoshSessionSnapshot(
            host: "192.0.2.1", port: 60001, key: endpoint.key, sequenceFloor: 5, inputAckedState: 1, hostState: 2,
            cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0))
        var dumped = ""
        dump(snapshot, to: &dumped)
        dump(endpoint, to: &dumped)
        for text in ["\(endpoint)", String(reflecting: endpoint), "\(snapshot)", String(reflecting: snapshot), dumped] {
            #expect(text.contains("redacted"))
            #expect(!text.contains(Self.key))
            #expect(!text.contains(keyBase64))
            #expect(!text.contains("16 bytes"))
        }
        #expect(MoshEndpoint(host: "h", port: 1, base64Key: "short") == nil)
    }

    @Test func snapshotIsCodable() throws {
        let snapshot = MoshSessionSnapshot(
            host: "2001:db8::1", port: 60001, key: Data(0..<16), sequenceFloor: 1 << 61, inputAckedState: UInt64.max - 5,
            hostState: 99, cols: 120, rows: 40, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(MoshSessionSnapshot.self, from: data) == snapshot)
        let plist = try PropertyListEncoder().encode(snapshot)
        #expect(try PropertyListDecoder().decode(MoshSessionSnapshot.self, from: plist) == snapshot)
    }

    @Test func errorMapping() {
        #expect(MoshError.udpUnreachable(.noResponse(afterSeconds: 8)).suggestsSSHFallback)
        #expect(MoshError.udpUnreachable(.portUnreachable).transportError == .connectionRefused)
        #expect(MoshError.serverNotInstalled.suggestsSSHFallback)
        #expect(!MoshError.ssh(.authenticationFailed).suggestsSSHFallback)
        #expect(MoshError.ssh(.authenticationFailed).transportError == .authenticationFailed)
        #expect(!MoshError.serverGone.suggestsSSHFallback)
        #expect(MoshError.udpUnreachable(.noResponse(afterSeconds: 8)).userMessage.contains("8 s"))
    }
}

@Suite struct RTTEstimatorTests {
    @Test func beforeTheFirstSample() {
        let estimator = RTTEstimator()
        #expect(estimator.srtt == nil)
        #expect(estimator.rto == 1000)
        #expect(estimator.sendInterval == 250)
    }

    @Test func firstSampleThenSmoothing() {
        var estimator = RTTEstimator()
        estimator.addSample(milliseconds: 100)
        #expect(estimator.srtt == 100)
        #expect(estimator.rttvar == 50)
        #expect(estimator.rto == 300)
        #expect(estimator.sendInterval == 50)
        estimator.addSample(milliseconds: 200)
        // RTTVAR = 3/4 * 50 + 1/4 * |100 - 200| = 62.5; SRTT = 7/8 * 100 + 1/8 * 200 = 112.5
        #expect(estimator.rttvar == 62.5)
        #expect(estimator.srtt == 112.5)
        #expect(estimator.rto == 363)
        #expect(estimator.sendInterval == 56)
    }

    @Test func clamps() {
        var fast = RTTEstimator()
        for _ in 0..<50 { fast.addSample(milliseconds: 1) }
        #expect(fast.rto == 50)
        #expect(fast.sendInterval == 20)
        var slow = RTTEstimator()
        for _ in 0..<50 { slow.addSample(milliseconds: 4000) }
        #expect(slow.rto == 1000)
        #expect(slow.sendInterval == 250)
        var odd = RTTEstimator()
        odd.addSample(milliseconds: -5)
        odd.addSample(milliseconds: .nan)
        #expect(odd.srtt == nil)
    }

    @Test func convergesToAStableLink() {
        var estimator = RTTEstimator()
        estimator.addSample(milliseconds: 900)
        for _ in 0..<100 { estimator.addSample(milliseconds: 80) }
        #expect(abs((estimator.srtt ?? 0) - 80) < 1)
        #expect(estimator.rto < 100)
        #expect(estimator.sendInterval == 40)
    }
}
