/// Why a config could not be loaded or saved.
public enum ConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Not valid TOML. Line and column are 1-based.
    case syntax(line: Int, column: Int, message: String)
    /// Valid TOML that the config cannot hold (e.g. a datetime value).
    case unsupportedTOML(String)
    /// The file was written by a newer Moshammer. Nothing was changed.
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case migrationFailed(from: Int, message: String)
    /// Decoding or validation failed. Contains every issue found, warnings included.
    case invalid([ConfigIssue])
    case storage(String)

    public var description: String {
        switch self {
        case .syntax(let line, let column, let message):
            "The config file is not valid TOML (line \(line), column \(column)): \(message)"
        case .unsupportedTOML(let message):
            "The config file contains something Moshammer cannot read: \(message)"
        case .unsupportedSchemaVersion(let found, let supported):
            "The config file uses schema version \(found), but this version of Moshammer supports up to \(supported). Update the app; the file was not changed."
        case .migrationFailed(let from, let message):
            "Could not upgrade the config file from schema version \(from): \(message). The file was not changed."
        case .invalid(let issues):
            (["The config file has problems:"] + issues.map { "  \($0)" }).joined(separator: "\n")
        case .storage(let message):
            "Could not read or write the config file: \(message)"
        }
    }

    /// The issues of `.invalid` (errors and warnings); empty for other cases.
    public var issues: [ConfigIssue] {
        if case .invalid(let all) = self { return all }
        return []
    }
}

/// A successfully loaded config.
public struct LoadedConfig: Sendable, Equatable {
    public var configuration: Configuration
    /// Non-fatal issues, e.g. unknown keys (which are kept).
    public var warnings: [ConfigIssue]
    /// Schema versions migrated from, in order; empty if the file was current. When not empty the
    /// caller should save (with a backup) so the file is upgraded on disk.
    public var migratedFrom: [Int]
    /// The text contains `#` comments, which a save will drop (ADR 0004): warn before the first save.
    public var hasComments: Bool
    /// Profiles whose `voice.mode` was changed from `review` to `auto_send` by the one-time
    /// voice default upgrade (`Configuration.upgradeVoiceDefaults`); empty for a current file.
    public var voiceModeUpgraded: [String]

    public init(configuration: Configuration, warnings: [ConfigIssue], migratedFrom: [Int], hasComments: Bool,
                voiceModeUpgraded: [String] = []) {
        self.configuration = configuration
        self.warnings = warnings
        self.migratedFrom = migratedFrom
        self.hasComments = hasComments
        self.voiceModeUpgraded = voiceModeUpgraded
    }
}

/// Text ↔ `Configuration`: parse → raw document → migrate → typed model → validate.
public enum ConfigCodec {
    /// Loads a whole config file.
    ///
    /// - Parameters:
    ///   - knownKeyIDs: ids in the key store; when given, `ssh_key` references are checked.
    ///   - migrations: the migration steps; tests inject fakes.
    public static func decode(_ text: String, knownKeyIDs: Set<String>? = nil,
                              migrations: MigrationRegistry = .standard) throws(ConfigError) -> LoadedConfig {
        try decode(text, knownKeyIDs: knownKeyIDs, migrations: migrations, isSnippet: false)
    }

    /// Writes canonical TOML: sorted keys, actions and buttons inline, no comments.
    public static func encode(_ configuration: Configuration) -> String {
        Configuration.emitter.emit(configuration.toTOML())
    }

    static func decode(_ text: String, knownKeyIDs: Set<String>?, migrations: MigrationRegistry,
                       isSnippet: Bool) throws(ConfigError) -> LoadedConfig {
        var doc = try parse(text)
        let log = IssueLog()
        var version = migrations.currentVersion
        switch doc["schema_version"] {
        case .integer(let v)?:
            version = Int(clamping: v)
        case nil where isSnippet:
            break  // snippets may omit it
        case nil:
            throw .invalid([ConfigIssue(.error, path: "schema_version",
                                        "is missing; add `schema_version = \(migrations.currentVersion)` at the top of the file")])
        case let other?:
            throw .invalid([ConfigIssue(.error, path: "schema_version", "must be an integer, found \(other.typeName)")])
        }
        let migrated = try migrations.migrate(&doc, from: version)

        var configuration = Configuration.decode(doc, log: log)
        // After the schema steps, before validation: a file from before the voice default
        // changed gets the new default once (also the profiles of an imported file).
        let upgraded = configuration.upgradeVoiceDefaults()
        if !isSnippet {
            configuration.validate(into: log, knownKeyIDs: knownKeyIDs)
        }
        let issues = dedupe(log.issues)
        if issues.contains(where: { $0.severity == .error }) {
            throw .invalid(issues)
        }
        return LoadedConfig(configuration: configuration, warnings: issues, migratedFrom: migrated,
                            hasComments: containsComments(text), voiceModeUpgraded: upgraded)
    }

    static func parse(_ text: String) throws(ConfigError) -> TOMLTable {
        do {
            // Every parsed TOML document is a table.
            return try AnyTOML.parse(text).tableValue ?? [:]
        } catch {
            switch error {
            case .syntax(let line, let column, let message): throw .syntax(line: line, column: column, message: message)
            case .unsupported(let message): throw .unsupportedTOML(message)
            }
        }
    }

    /// Reads only `schema_version`, if the text parses. Used to refuse overwriting newer files.
    static func schemaVersion(of text: String) -> Int? {
        guard let doc = try? parse(text), case .integer(let v)? = doc["schema_version"] else { return nil }
        return Int(clamping: v)
    }

    /// Decoding and validation can notice the same problem (a missing host is also an empty
    /// host), and a broken element is decoded as a placeholder whose fields also look wrong. Keep
    /// the first error for a path and drop later errors at or below it; warnings once per path.
    static func dedupe(_ issues: [ConfigIssue]) -> [ConfigIssue] {
        var errorPaths: [String] = []
        var seenWarnings = Set<String>()
        return issues.filter { issue in
            switch issue.severity {
            case .warning:
                return seenWarnings.insert(issue.path).inserted
            case .error:
                if errorPaths.contains(where: { isSame(issue.path, orBelow: $0) }) { return false }
                errorPaths.append(issue.path)
                return true
            }
        }
    }

    private static func isSame(_ path: String, orBelow ancestor: String) -> Bool {
        guard path.hasPrefix(ancestor) else { return false }
        if path.count == ancestor.count || ancestor.isEmpty { return true }
        let next = path[path.index(path.startIndex, offsetBy: ancestor.count)]
        return next == "." || next == "["
    }

    /// True if the TOML text has a `#` comment outside strings.
    public static func containsComments(_ text: String) -> Bool {
        var i = text.unicodeScalars.startIndex
        let s = text.unicodeScalars
        func starts(with p: String, at j: String.UnicodeScalarView.Index) -> Bool {
            s[j...].starts(with: p.unicodeScalars)
        }
        while i < s.endIndex {
            let c = s[i]
            if c == "#" { return true }
            if c == "\"" || c == "'" {
                let triple = String(repeating: String(c), count: 3)
                if starts(with: triple, at: i) {
                    // Multi-line string: skip to the closing triple quote.
                    i = s.index(i, offsetBy: 3)
                    while i < s.endIndex && !starts(with: triple, at: i) {
                        if c == "\"" && s[i] == "\\" { i = s.index(after: i) }
                        if i < s.endIndex { i = s.index(after: i) }
                    }
                    i = s.index(i, offsetBy: 3, limitedBy: s.endIndex) ?? s.endIndex
                    continue
                }
                i = s.index(after: i)
                while i < s.endIndex && s[i] != c && s[i] != "\n" {
                    if c == "\"" && s[i] == "\\" { i = s.index(after: i) }
                    if i < s.endIndex { i = s.index(after: i) }
                }
            }
            if i < s.endIndex { i = s.index(after: i) }
        }
        return false
    }
}
