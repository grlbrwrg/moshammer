import Testing
import Transport

@testable import SessionKit

/// Output captured from Zellij 0.45.1 (`zellij list-sessions -n`) on the docker test server
/// and a desktop install; session names replaced, format untouched (note the trailing
/// space after `]`).
@Suite struct ZellijSessionsTests {
    @Test func commandRunsInALoginShell() {
        #expect(ZellijSessions.listCommand == "exec $SHELL -lc 'zellij list-sessions -n'")
    }

    @Test func parsesCapturedOutput() {
        let stdout = "cap-two [Created 1s ago] \ncap one [Created 1s ago] \n"
        #expect(
            ZellijSessions.parse(stdout: stdout, stderr: "", exitStatus: 0)
                == .sessions([
                    ZellijSession(name: "cap-two", createdAgo: "1s"),
                    ZellijSession(name: "cap one", createdAgo: "1s"),
                ]))
    }

    @Test func parsesLongAgesAndCurrent() {
        let stdout = """
            work [Created 13days 21h 57m 1s ago] 
            agents [Created 2h 16m 10s ago] 
            cap-y [Created 1m 18s ago] (current)

            """
        guard case .sessions(let sessions) = ZellijSessions.parse(stdout: stdout, stderr: "", exitStatus: 0) else {
            Issue.record("not parsed")
            return
        }
        #expect(sessions.map(\.name) == ["work", "agents", "cap-y"])
        #expect(sessions[0].createdAgo == "13days 21h 57m 1s")
        #expect(sessions[0].subtitle == "created 13days 21h ago")
        #expect(sessions[1].subtitle == "created 2h 16m ago")
        #expect(sessions.map(\.isCurrent) == [false, false, true])
        #expect(sessions[2].subtitle == "current · created 1m 18s ago")
        #expect(sessions.allSatisfy { !$0.isExited })
    }

    /// The format of a resurrectable session, as Zellij 0.45 prints it. (Not captured from
    /// the test server: its killed sessions are deleted rather than kept for resurrection.)
    @Test func parsesExitedSessions() {
        let stdout = "old [Created 3days 2h ago] (EXITED - attach to resurrect)\nlive [Created 5m ago] \n"
        #expect(
            ZellijSessions.parse(stdout: stdout, stderr: "", exitStatus: 0)
                == .sessions([
                    ZellijSession(name: "old", createdAgo: "3days 2h", isExited: true),
                    ZellijSession(name: "live", createdAgo: "5m"),
                ]))
        #expect(ZellijSession(name: "old", createdAgo: "3days 2h", isExited: true).subtitle == "exited · created 3days 2h ago")
    }

    @Test func noSessions() {
        // Captured: the text goes to stderr, exit status 1.
        #expect(
            ZellijSessions.parse(stdout: "", stderr: "No active zellij sessions found.\n", exitStatus: 1)
                == .sessions([]))
        #expect(ZellijSessions.parse(stdout: "", stderr: "", exitStatus: 0) == .sessions([]))
    }

    @Test func zellijMissing() {
        // bash, sh and fish, via `exec $SHELL -lc`.
        #expect(
            ZellijSessions.parse(stdout: "", stderr: "bash: line 1: zellij: command not found\n", exitStatus: 127)
                == .zellijMissing)
        #expect(ZellijSessions.parse(stdout: "", stderr: "sh: 1: zellij: not found\n", exitStatus: 127) == .zellijMissing)
        #expect(
            ZellijSessions.parse(stdout: "", stderr: "fish: Unknown command: zellij\n", exitStatus: 127)
                == .zellijMissing)
        #expect(ZellijSessions.parse(stdout: "", stderr: "", exitStatus: 127) == .zellijMissing)
    }

    @Test func otherFailures() {
        #expect(
            ZellijSessions.parse(stdout: "", stderr: "something broke", exitStatus: 2)
                == .failed("Listing the Zellij sessions failed (exit status 2)."))
        #expect(
            ZellijSessions.parse(stdout: "", stderr: "", exitStatus: nil)
                == .failed("Listing the Zellij sessions failed."))
    }

    @Test func ignoresShellGreetingsAndColours() {
        // A login shell may print something first; only session lines count.
        let stdout = "Welcome to devbox!\nLast login: yesterday\nwork [Created 5m ago] \n"
        #expect(
            ZellijSessions.parse(stdout: stdout, stderr: "", exitStatus: 0)
                == .sessions([ZellijSession(name: "work", createdAgo: "5m")]))
        #expect(ZellijSessions.parseLine("no marker here") == nil)
        #expect(ZellijSessions.parseLine(" [Created 5m ago] ") == nil, "no name")
        #expect(ZellijSessions.parseLine("x [Created 5m]") == nil)
    }

    @Test func namesWithSpacesAndBrackets() {
        #expect(ZellijSessions.parseLine("my [odd] name [Created 2s ago] ")?.name == "my [odd] name")
        #expect(ZellijSessions.parseLine("a [Created b [Created 2s ago] ")?.name == "a [Created b")
    }

    // MARK: Names

    @Test func acceptsOrdinaryNames() {
        #expect(ZellijSessions.validateName("work") == .success("work"))
        #expect(ZellijSessions.validateName("  my session  ") == .success("my session"))
        #expect(ZellijSessions.validateName("it's \"quoted\" $HOME `x`") == .success("it's \"quoted\" $HOME `x`"))
        #expect(ZellijSessions.validateName("größe-日本") == .success("größe-日本"))
    }

    @Test func rejectsUnusableNames() {
        #expect(ZellijSessions.validateName("") == .failure(.empty))
        #expect(ZellijSessions.validateName("   ") == .failure(.empty))
        #expect(ZellijSessions.validateName("a\nb") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\rb") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\tb") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\u{1b}[31mb") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\u{0}b") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\u{7f}") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\u{85}b") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a\u{2028}b") == .failure(.controlCharacter))
        #expect(ZellijSessions.validateName("a/b") == .failure(.slash))
        #expect(ZellijSessions.validateName("-c") == .failure(.leadingDash))
        #expect(ZellijSessions.validateName("--help") == .failure(.leadingDash))
        #expect(ZellijSessions.validateName(String(repeating: "x", count: 65)) == .failure(.tooLong))
        #expect(ZellijSessions.validateName(String(repeating: "x", count: 64)).isSuccess)
        #expect(ZellijSessions.validateName(String(repeating: "ä", count: 33)) == .failure(.tooLong), "bytes, not characters")
    }

    // MARK: Quoting

    @Test func commandsQuoteTheName() throws {
        #expect(try ZellijSessions.attachCommand(name: "work") == "zellij attach 'work'")
        #expect(try ZellijSessions.attachOrCreateCommand(name: "work") == "zellij attach -c 'work'")
        #expect(try ZellijSessions.attachCommand(name: "my session") == "zellij attach 'my session'")
        #expect(try ZellijSessions.attachOrCreateCommand(name: "it's") == "zellij attach -c 'it'\\''s'")
        // Nothing in the name is expanded by the shell.
        #expect(
            try ZellijSessions.attachCommand(name: "$(reboot); `id` \"x\" \\")
                == "zellij attach '$(reboot); `id` \"x\" \\'")
        #expect(throws: ZellijSessions.NameProblem.controlCharacter) {
            _ = try ZellijSessions.attachCommand(name: "a\nrm -rf ~")
        }
        #expect(throws: ZellijSessions.NameProblem.leadingDash) {
            _ = try ZellijSessions.attachOrCreateCommand(name: "-x")
        }
    }

    /// The startup command is wrapped once more for the login shell (Transport).
    @Test func survivesTheLoginShellWrapping() throws {
        let command = try ZellijSessions.attachOrCreateCommand(name: "it's a test")
        let plan = ProfileConnectionPlan(
            profile: .init(id: "dev", name: "Dev", host: "h", user: "u")
        ).withStartupCommand(command)
        #expect(
            plan.startupCommand?.execString
                == "exec $SHELL -lc 'zellij attach -c '\\''it'\\''\\'\\'''\\''s a test'\\'''")
        #expect(ProfileConnectionPlan(profile: .init(id: "dev", name: "Dev", host: "h", user: "u"))
            .withStartupCommand("  ").startupCommand == nil)
    }
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
