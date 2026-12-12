import Foundation
import Testing
@testable import MoshammerConfig

enum Fixture {
    /// The fixture directory next to this file (no SwiftPM resources needed).
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func read(_ name: String) throws -> String {
        String(decoding: try Data(contentsOf: directory.appendingPathComponent(name)), as: UTF8.self)
    }

    static func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }

    /// Set `MOSHAMMER_UPDATE_GOLDEN=1` to rewrite golden files instead of comparing.
    static var updating: Bool { ProcessInfo.processInfo.environment["MOSHAMMER_UPDATE_GOLDEN"] == "1" }
}

/// A line diff (LCS) for readable golden-test failures.
func lineDiff(expected: String, actual: String) -> String {
    let a = expected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let b = actual.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in stride(from: a.count - 1, through: 0, by: -1) {
        for j in stride(from: b.count - 1, through: 0, by: -1) {
            lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
        }
    }
    var out: [String] = []
    var i = 0, j = 0
    while i < a.count || j < b.count {
        if i < a.count && j < b.count && a[i] == b[j] {
            i += 1; j += 1
        } else if j < b.count && (i == a.count || lcs[i][j + 1] >= lcs[i + 1][j]) {
            out.append("+\(j + 1): \(b[j])"); j += 1
        } else {
            out.append("-\(i + 1): \(a[i])"); i += 1
        }
    }
    return out.joined(separator: "\n")
}

/// Decodes and expects success.
func load(_ text: String, knownKeyIDs: Set<String>? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws -> LoadedConfig {
    do {
        return try ConfigCodec.decode(text, knownKeyIDs: knownKeyIDs)
    } catch {
        Issue.record("unexpected load error: \(error)", sourceLocation: sourceLocation)
        throw error
    }
}

/// Decodes and returns the issues of an `.invalid` error (empty if it loaded).
func issues(_ text: String, knownKeyIDs: Set<String>? = nil) -> [ConfigIssue] {
    do {
        _ = try ConfigCodec.decode(text, knownKeyIDs: knownKeyIDs)
        return []
    } catch {
        return error.issues
    }
}

/// The paths of error-severity issues.
func errorPaths(_ issues: [ConfigIssue]) -> [String] {
    issues.filter { $0.severity == .error }.map(\.path)
}

/// The default config's TOML with a profile, as a base for tests.
let sampleProfileTOML = #"""
[[profiles]]
id = "devbox"
name = "Dev box"
host = "dev.example.com"
user = "alice"
transport = "mosh"
ssh_key = "ed25519-main"

[profiles.scroll]
mode = "keys"
up = { key = "up", alt = true }
down = { key = "down", alt = true }

[[profiles]]
id = "pi"
name = "Pi"
host = "10.0.0.5"
port = 2222
user = "pi"
startup_command = ""
theme = "solarized-light"
"""#

/// The fresh install of the builds before ADR 0029: one key bar and one gesture map. Most
/// tests are written against it (indices like `keybars[1]` in their expectations).
let baseConfiguration: Configuration = {
    var c = Presets.defaultConfiguration
    c.keyBars = [Presets.claudeZellijKeyBar]
    c.gestureMaps = [Presets.defaultGestureMap]
    return c
}()

func defaultTOML(appending extra: String = "") -> String {
    ConfigCodec.encode(baseConfiguration) + "\n" + extra
}

/// As `defaultTOML`, from today's fresh install.
func freshTOML(appending extra: String = "") -> String {
    ConfigCodec.encode(Presets.defaultConfiguration) + "\n" + extra
}
