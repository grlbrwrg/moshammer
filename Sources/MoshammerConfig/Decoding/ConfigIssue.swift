/// One problem found in a config file, with a path such as `profiles[1].port`.
///
/// Array indices in paths are 0-based, in file order.
public struct ConfigIssue: Sendable, Equatable, CustomStringConvertible {
    public enum Severity: String, Sendable, Equatable {
        /// The file cannot be used until this is fixed.
        case error
        /// The file loads; the user may still want to look (e.g. an unknown key, which is kept).
        case warning
    }

    public var severity: Severity
    public var path: String
    public var message: String

    public init(_ severity: Severity, path: String, _ message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    public var description: String {
        path.isEmpty ? "\(severity.rawValue): \(message)" : "\(severity.rawValue): \(path): \(message)"
    }
}

/// Collects issues during decoding and validation. Internal and single-threaded.
final class IssueLog {
    private(set) var issues: [ConfigIssue] = []

    func error(_ path: String, _ message: String) {
        issues.append(ConfigIssue(.error, path: path, message))
    }

    func warning(_ path: String, _ message: String) {
        issues.append(ConfigIssue(.warning, path: path, message))
    }

    var hasErrors: Bool { issues.contains { $0.severity == .error } }
}

enum Path {
    static func key(_ base: String, _ key: String) -> String {
        let k = TOMLEmitter.key(key)
        return base.isEmpty ? k : "\(base).\(k)"
    }

    static func index(_ base: String, _ i: Int) -> String { "\(base)[\(i)]" }
}

/// Reads typed values from one table, logs problems with paths, and remembers which keys the
/// schema knows so that the rest can be kept as `extra`.
struct TableReader {
    let table: TOMLTable
    let path: String
    let log: IssueLog
    private(set) var known: Set<String> = []

    init(_ table: TOMLTable, path: String, log: IssueLog) {
        self.table = table
        self.path = path
        self.log = log
    }

    func at(_ key: String) -> String { Path.key(path, key) }

    /// Marks `key` as known and returns its raw value, if present.
    mutating func raw(_ key: String) -> AnyTOML? {
        known.insert(key)
        return table[key]
    }

    private func mismatch(_ key: String, expected: String, found: AnyTOML) {
        log.error(at(key), "must be \(expected), found \(found.typeName)")
    }

    mutating func string(_ key: String) -> String? {
        guard let v = raw(key) else { return nil }
        guard case .string(let s) = v else { mismatch(key, expected: "a string", found: v); return nil }
        return s
    }

    mutating func requiredString(_ key: String, what: String) -> String {
        if table[key] == nil {
            known.insert(key)
            log.error(at(key), "is missing; \(what)")
            return ""
        }
        return string(key) ?? ""
    }

    mutating func string(_ key: String, default d: String) -> String { string(key) ?? d }

    mutating func int(_ key: String) -> Int? {
        guard let v = raw(key) else { return nil }
        guard case .integer(let i) = v else { mismatch(key, expected: "an integer", found: v); return nil }
        guard let n = Int(exactly: i) else { log.error(at(key), "is out of range"); return nil }
        return n
    }

    mutating func int(_ key: String, default d: Int) -> Int { int(key) ?? d }

    mutating func bool(_ key: String, default d: Bool) -> Bool {
        guard let v = raw(key) else { return d }
        guard case .boolean(let b) = v else { mismatch(key, expected: "true or false", found: v); return d }
        return b
    }

    /// Accepts integers as well (`font_size = 13`).
    mutating func double(_ key: String, default d: Double) -> Double {
        guard let v = raw(key) else { return d }
        switch v {
        case .float(let x): return x
        case .integer(let i): return Double(i)
        default: mismatch(key, expected: "a number", found: v); return d
        }
    }

    mutating func enumValue<E: ConfigEnum>(_ key: String, default d: E) -> E {
        guard let s = string(key) else { return d }
        guard let e = E(rawValue: s) else {
            log.error(at(key), "unknown value \"\(s)\"; allowed: \(E.allowedValues.joined(separator: ", "))")
            return d
        }
        return e
    }

    mutating func table(_ key: String) -> TOMLTable? {
        guard let v = raw(key) else { return nil }
        guard case .table(let t) = v else { mismatch(key, expected: "a table", found: v); return nil }
        return t
    }

    mutating func array(_ key: String) -> [AnyTOML]? {
        guard let v = raw(key) else { return nil }
        guard case .array(let a) = v else { mismatch(key, expected: "an array", found: v); return nil }
        return a
    }

    /// Keys the schema does not know. They are kept and written back unchanged; each one gets a
    /// warning so that typos in hand-edited files are visible.
    func extra() -> TOMLTable {
        let unknown = table.filter { !known.contains($0.key) }
        for key in unknown.keys.sorted() {
            log.warning(at(key), "is not a known setting; it is kept unchanged")
        }
        return unknown
    }
}

extension Dictionary where Key == String, Value == AnyTOML {
    /// `extra` overlaid with the known keys (known keys win).
    func merging(known: TOMLTable) -> TOMLTable {
        merging(known) { _, new in new }
    }
}
