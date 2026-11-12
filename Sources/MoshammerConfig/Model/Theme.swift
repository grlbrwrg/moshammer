/// A theme (`[[themes]]`): font and colours. Colours are `#rrggbb` strings.
public struct Theme: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var fontFamily: String
    public var fontSize: Double
    public var foreground: String
    public var background: String
    public var cursor: String
    /// The colour of the text selection highlight, drawn translucent over the text. `nil`
    /// (the key is absent): the app picks a blue that suits the background.
    public var selection: String?
    /// ANSI colours 0–15: black, red, green, yellow, blue, magenta, cyan, white, then the bright ones.
    public var palette: [String]
    public var extra: TOMLTable

    public init(id: String, name: String, fontFamily: String = Theme.defaultFontFamily, fontSize: Double = 13,
                foreground: String, background: String, cursor: String, selection: String? = nil,
                palette: [String], extra: TOMLTable = [:]) {
        self.id = id
        self.name = name
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.selection = selection
        self.palette = palette
        self.extra = extra
    }

    /// Ships with iOS. The bundled families are in `FontCatalog`.
    public static let defaultFontFamily = "Menlo"
    public static let fontSizeRange: ClosedRange<Double> = 6...48
}

/// An sRGB colour parsed from `#rrggbb`.
public struct RGBColor: Sendable, Equatable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Accepts exactly `#` followed by six hex digits (either case).
    public init?(hex: String) {
        let s = Array(hex.utf8)
        guard s.count == 7, s[0] == UInt8(ascii: "#") else { return nil }
        func byte(_ i: Int) -> UInt8? {
            guard let hi = Self.nibble(s[i]), let lo = Self.nibble(s[i + 1]) else { return nil }
            return hi << 4 | lo
        }
        guard let r = byte(1), let g = byte(3), let b = byte(5) else { return nil }
        self.init(red: r, green: g, blue: b)
    }

    /// What people type into a colour field: `#rrggbb`, `rrggbb`, `#rgb` or `rgb`, either case,
    /// with spaces around it.
    public init?(lenientHex text: String) {
        var s = Array(text.utf8.filter { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") })
        if s.first == UInt8(ascii: "#") { s.removeFirst() }
        if s.count == 3 { s = s.flatMap { [$0, $0] } }
        guard s.count == 6 else { return nil }
        self.init(hex: "#" + String(decoding: s, as: UTF8.self))
    }

    /// `#rrggbb`, lowercase: the form written to the config file.
    public var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [UInt8(ascii: "#")]
        for byte in [red, green, blue] {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

// MARK: - TOML

extension Theme {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> Theme {
        var r = TableReader(t, path: path, log: log)
        let id = r.requiredString("id", what: "every theme needs a stable id")
        let name = r.string("name", default: id)
        let fontFamily = r.string("font_family", default: Theme.defaultFontFamily)
        let fontSize = r.double("font_size", default: 13)
        let foreground = r.requiredString("foreground", what: "a theme needs a foreground colour such as \"#d0d0d0\"")
        let background = r.requiredString("background", what: "a theme needs a background colour such as \"#1c1c1c\"")
        let cursor = r.string("cursor", default: foreground)
        let selection = r.string("selection")
        var palette: [String] = []
        if let raw = r.array("palette") {
            for (i, v) in raw.enumerated() {
                if let s = v.stringValue {
                    palette.append(s)
                } else {
                    log.error(Path.index(r.at("palette"), i), "must be a colour string such as \"#cc0000\", found \(v.typeName)")
                    palette.append("")
                }
            }
        } else if t["palette"] == nil {
            log.error(r.at("palette"), "is missing; a theme needs 16 colours")
        }
        return Theme(id: id, name: name, fontFamily: fontFamily, fontSize: fontSize, foreground: foreground,
                     background: background, cursor: cursor, selection: selection, palette: palette, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var known: [String: AnyTOML] = [
            "id": .string(id), "name": .string(name), "font_family": .string(fontFamily), "font_size": .float(fontSize),
            "foreground": .string(foreground), "background": .string(background), "cursor": .string(cursor),
            "palette": .array(palette.map { .string($0) }),
        ]
        // Written only when set, so files without it stay as they are.
        if let selection { known["selection"] = .string(selection) }
        return .table(extra.merging(known: known))
    }
}
