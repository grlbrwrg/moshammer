/// One font family shipped inside the app (Support/Fonts, OFL 1.1; see ADR 0013).
public struct BundledFontFamily: Sendable, Equatable {
    /// The family name, as written in `font_family`.
    public var name: String
    /// PostScript names of the four faces.
    public var regular: String
    public var bold: String
    public var italic: String
    public var boldItalic: String
    /// The font files in the app bundle.
    public var files: [String]

    /// PostScript names in the order regular, bold, italic, bold italic.
    public var faces: [String] { [regular, bold, italic, boldItalic] }
}

/// The values `font_family` understands, and how a name maps onto a font.
///
/// Names are compared without case, spaces, `-` and `_`, so `"JetBrains Mono"`,
/// `"jetbrains-mono"` and `"JetBrainsMono"` are the same family.
public enum FontCatalog {
    /// `font_family = "system"`: the system monospaced font (SF Mono).
    public static let systemName = "system"
    /// Ships with iOS; the default of a theme.
    public static let menloName = "Menlo"

    public static let bundled: [BundledFontFamily] = [
        BundledFontFamily(
            name: "JetBrains Mono", regular: "JetBrainsMono-Regular", bold: "JetBrainsMono-Bold",
            italic: "JetBrainsMono-Italic", boldItalic: "JetBrainsMono-BoldItalic",
            files: ["JetBrainsMono-Regular.ttf", "JetBrainsMono-Bold.ttf", "JetBrainsMono-Italic.ttf",
                    "JetBrainsMono-BoldItalic.ttf"]),
        BundledFontFamily(
            name: "IBM Plex Mono", regular: "IBMPlexMono", bold: "IBMPlexMono-Bold",
            italic: "IBMPlexMono-Italic", boldItalic: "IBMPlexMono-BoldItalic",
            files: ["IBMPlexMono-Regular.ttf", "IBMPlexMono-Bold.ttf", "IBMPlexMono-Italic.ttf",
                    "IBMPlexMono-BoldItalic.ttf"]),
        BundledFontFamily(
            name: "Source Code Pro", regular: "SourceCodePro-Regular", bold: "SourceCodePro-Bold",
            italic: "SourceCodePro-It", boldItalic: "SourceCodePro-BoldIt",
            files: ["SourceCodePro-Regular.ttf", "SourceCodePro-Bold.ttf", "SourceCodePro-It.ttf",
                    "SourceCodePro-BoldIt.ttf"]),
    ]

    public enum Resolution: Sendable, Equatable {
        /// The system monospaced font.
        case system
        case menlo
        case bundled(BundledFontFamily)
        /// Not a name the app knows: try a font of that family installed on the device, and
        /// fall back to the system monospaced font.
        case installed(String)
    }

    /// The names the font picker offers, in order: bundled families, Menlo, system.
    public static let familyNames: [String] = bundled.map(\.name) + [menloName, systemName]

    /// What the picker shows for a family name.
    public static func displayName(_ family: String) -> String {
        switch resolve(family) {
        case .system: "System (SF Mono)"
        case .menlo: "Menlo"
        case .bundled(let f): f.name
        case .installed(let name): name
        }
    }

    public static func resolve(_ family: String) -> Resolution {
        let key = normalize(family)
        if systemAliases.contains(key) { return .system }
        if key == "menlo" { return .menlo }
        if let match = bundled.first(where: { normalize($0.name) == key }) { return .bundled(match) }
        return .installed(family)
    }

    /// The spelling the picker uses for `family` (so a hand-written `"jetbrains-mono"` selects
    /// the JetBrains Mono row); unknown names are returned unchanged.
    public static func canonicalName(_ family: String) -> String {
        switch resolve(family) {
        case .system: systemName
        case .menlo: menloName
        case .bundled(let f): f.name
        case .installed(let name): name
        }
    }

    /// False for names that only an installed font could satisfy (a validation warning).
    public static func isKnown(_ family: String) -> Bool {
        if case .installed = resolve(family) { return false }
        return true
    }

    private static let systemAliases: Set<String> = ["system", "sfmono", "monospace", "monospaced"]

    static func normalize(_ name: String) -> String {
        var out = ""
        for scalar in name.unicodeScalars where scalar != " " && scalar != "-" && scalar != "_" {
            if scalar >= "A" && scalar <= "Z" {
                out.unicodeScalars.append(Unicode.Scalar(scalar.value + 32)!)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
