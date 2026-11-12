import TOML

/// A dynamically typed TOML value: the raw document model.
///
/// mattt/swift-toml 2.1.0 has a public `TOMLValue` but no public function that parses into it,
/// so we parse through `Decodable` (ADR 0004). Datetimes are not part of the schema and are not
/// supported; a file that contains one fails to load with a readable error.
public enum AnyTOML: Sendable, Equatable {
    case string(String)
    case integer(Int64)
    case float(Double)
    case boolean(Bool)
    case array([AnyTOML])
    case table([String: AnyTOML])

    /// The TOML type name, used in error messages.
    public var typeName: String {
        switch self {
        case .string: "string"
        case .integer: "integer"
        case .float: "float"
        case .boolean: "boolean"
        case .array: "array"
        case .table: "table"
        }
    }

    public var tableValue: [String: AnyTOML]? {
        if case .table(let t) = self { t } else { nil }
    }

    public var arrayValue: [AnyTOML]? {
        if case .array(let a) = self { a } else { nil }
    }

    public var stringValue: String? {
        if case .string(let s) = self { s } else { nil }
    }

    public var integerValue: Int64? {
        if case .integer(let i) = self { i } else { nil }
    }

    /// Key lookup on a table; `nil` for other values. Setting on a non-table is a no-op.
    public subscript(key: String) -> AnyTOML? {
        get { tableValue?[key] }
        set {
            guard case .table(var t) = self else { return }
            t[key] = newValue
            self = .table(t)
        }
    }
}

/// A TOML table: string keys to values.
public typealias TOMLTable = [String: AnyTOML]

extension AnyTOML: Decodable {
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        if let c = try? decoder.container(keyedBy: Key.self) {
            var d: TOMLTable = [:]
            for k in c.allKeys { d[k.stringValue] = try c.decode(AnyTOML.self, forKey: k) }
            self = .table(d)
        } else if var u = try? decoder.unkeyedContainer() {
            var a: [AnyTOML] = []
            while !u.isAtEnd { a.append(try u.decode(AnyTOML.self)) }
            self = .array(a)
        } else {
            // The library's single-value container is strict for Bool and integers, so the order
            // below keeps `1` an integer and `1.0` a float.
            let s = try decoder.singleValueContainer()
            if let b = try? s.decode(Bool.self) {
                self = .boolean(b)
            } else if let i = try? s.decode(Int64.self) {
                self = .integer(i)
            } else if let x = try? s.decode(Double.self) {
                self = .float(x)
            } else if let str = try? s.decode(String.self) {
                self = .string(str)
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "unsupported TOML value (dates and times are not supported in this file)"
                    )
                )
            }
        }
    }
}

/// Errors from turning TOML text into an `AnyTOML` document.
public enum TOMLParseError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A syntax error. Line and column are 1-based.
    case syntax(line: Int, column: Int, message: String)
    /// Valid TOML that the dynamic model cannot represent (e.g. datetimes), or a size limit.
    case unsupported(String)

    public var description: String {
        switch self {
        case .syntax(let line, let column, let message):
            "TOML syntax error at line \(line), column \(column): \(message)"
        case .unsupported(let message):
            "Unsupported TOML: \(message)"
        }
    }
}

extension AnyTOML {
    /// Parses a TOML document. The result is always a table.
    public static func parse(_ text: String) throws(TOMLParseError) -> AnyTOML {
        let decoder = TOMLDecoder()  // not Sendable: one per call (ADR 0004)
        do {
            return try decoder.decode(AnyTOML.self, from: text)
        } catch let error as TOMLDecodingError {
            switch error {
            case .invalidSyntax(let line, let column, let message):
                throw .syntax(line: line, column: column, message: message)
            default:
                throw .unsupported(error.description)
            }
        } catch let error as DecodingError {
            switch error {
            case .dataCorrupted(let ctx), .typeMismatch(_, let ctx), .valueNotFound(_, let ctx), .keyNotFound(_, let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                throw .unsupported(path.isEmpty ? ctx.debugDescription : "\(path): \(ctx.debugDescription)")
            @unknown default:
                throw .unsupported("\(error)")
            }
        } catch {
            throw .unsupported("\(error)")
        }
    }
}
