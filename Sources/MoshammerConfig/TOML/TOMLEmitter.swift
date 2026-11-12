/// Writes an `AnyTOML` table as canonical TOML.
///
/// We use our own emitter instead of `TOMLEncoder` because the library writes every nested
/// table as a `[section]`; actions would turn into `[keybars.pages.buttons.action]` headers.
/// Canonical form:
/// - keys sorted (Swift `String` order) at every level;
/// - per table: plain keys first, then `[sub.tables]`, then `[[arrays.of.tables]]`;
/// - a table or array of tables whose *schema path* (key names, no indices) is accepted by
///   `inline` is written inline (`{ key = "esc" }`), and so is everything inside it;
/// - an inline array that does not fit in `maxLineWidth` is broken over several lines: one
///   element per line if it holds tables, otherwise packed;
/// - strings use basic quotes; control characters as `\b \t \n \f \r` or `\u00XX`.
/// Comments are not kept (ADR 0004).
public struct TOMLEmitter: Sendable {
    public var inline: @Sendable ([String]) -> Bool
    public var maxLineWidth: Int

    public init(maxLineWidth: Int = 90, inline: @escaping @Sendable ([String]) -> Bool = { _ in false }) {
        self.inline = inline
        self.maxLineWidth = maxLineWidth
    }

    public func emit(_ root: TOMLTable) -> String {
        var out = ""
        emitTable(root, header: [], schema: [], into: &out)
        while out.hasPrefix("\n") { out.removeFirst() }
        return out
    }

    private func emitTable(_ table: TOMLTable, header: [String], schema: [String], into out: inout String) {
        var simple: [String] = []
        var sections: [String] = []
        var arrays: [String] = []
        for key in table.keys.sorted() {
            switch table[key]! {
            case .table where !inline(schema + [key]):
                sections.append(key)
            case .array(let items) where !items.isEmpty && items.allSatisfy({ $0.tableValue != nil }) && !inline(schema + [key]):
                arrays.append(key)
            default:
                simple.append(key)
            }
        }
        for key in simple {
            let prefix = "\(Self.key(key)) = "
            out += prefix + value(table[key]!, column: prefix.count, topLevel: true) + "\n"
        }
        for key in sections {
            let path = header + [key]
            out += "\n[\(path.map(Self.key).joined(separator: "."))]\n"
            emitTable(table[key]!.tableValue!, header: path, schema: schema + [key], into: &out)
        }
        for key in arrays {
            let path = header + [key]
            for item in table[key]!.arrayValue! {
                out += "\n[[\(path.map(Self.key).joined(separator: "."))]]\n"
                emitTable(item.tableValue!, header: path, schema: schema + [key], into: &out)
            }
        }
    }

    /// Renders a value inline. `column` is where the value starts, for line-width decisions.
    private func value(_ v: AnyTOML, column: Int, topLevel: Bool) -> String {
        switch v {
        case .string(let s): return Self.quote(s)
        case .integer(let i): return String(i)
        case .float(let x): return Self.float(x)
        case .boolean(let b): return b ? "true" : "false"
        case .table(let t):
            if t.isEmpty { return "{}" }
            let items = t.keys.sorted().map { "\(Self.key($0)) = \(value(t[$0]!, column: 0, topLevel: false))" }
            return "{ \(items.joined(separator: ", ")) }"
        case .array(let a):
            let items = a.map { value($0, column: 0, topLevel: false) }
            let single = "[\(items.joined(separator: ", "))]"
            guard topLevel, a.count > 1, column + single.count > maxLineWidth else { return single }
            if a.contains(where: { $0.tableValue != nil || $0.arrayValue != nil }) {
                return "[\n" + items.map { "  \($0),\n" }.joined() + "]"
            }
            // Pack scalars into lines of at most maxLineWidth.
            var lines: [String] = []
            var line = ""
            for item in items {
                let candidate = line.isEmpty ? "  \(item)," : "\(line) \(item),"
                if !line.isEmpty && candidate.count > maxLineWidth {
                    lines.append(line)
                    line = "  \(item),"
                } else {
                    line = candidate
                }
            }
            if !line.isEmpty { lines.append(line) }
            return "[\n" + lines.map { $0 + "\n" }.joined() + "]"
        }
    }

    static func key(_ k: String) -> String {
        let bare = !k.isEmpty && k.unicodeScalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "_" || s == "-"
        }
        return bare ? k : quote(k)
    }

    static func quote(_ s: String) -> String {
        var r = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": r += "\\\""
            case "\\": r += "\\\\"
            case "\n": r += "\\n"
            case "\r": r += "\\r"
            case "\t": r += "\\t"
            case "\u{08}": r += "\\b"
            case "\u{0C}": r += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    let hex = String(scalar.value, radix: 16)
                    r += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    r.unicodeScalars.append(scalar)
                }
            }
        }
        return r + "\""
    }

    static func float(_ x: Double) -> String {
        if x.isNaN { return "nan" }
        if x.isInfinite { return x > 0 ? "inf" : "-inf" }
        let s = String(x)  // "1.0", "0.25", "1e-07", "1e+20": all valid TOML floats
        return s.contains(".") || s.contains("e") ? s : s + ".0"
    }
}
