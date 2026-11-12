#if canImport(UIKit)
import CoreText
import MoshammerConfig
import UIKit

/// The four faces of the terminal font, created at *pixel* size: the
/// rasterizer works in device pixels, so glyph origins are whole pixels and
/// no scale transform is involved.
struct TerminalFontSet {
    /// Indexed by `Variant.rawValue`.
    let fonts: [CTFont]
    let metrics: CellMetrics
    /// Pixels; the underline's top edge sits `underlineOffsetPx` below the baseline.
    let underlineOffsetPx: Int
    let lineThicknessPx: Int
    /// Pixels above the baseline for the strikethrough.
    let strikethroughOffsetPx: Int

    struct Variant: OptionSet, Hashable {
        let rawValue: Int
        static let bold = Variant(rawValue: 1)
        static let italic = Variant(rawValue: 2)
    }

    /// The font actually used is not the one the theme names (an unknown family, or a bundled
    /// file that is missing): the system monospaced font stands in.
    let usedFallback: Bool

    init(choice: TerminalFontChoice, pointSize: CGFloat, scale: CGFloat) {
        let size = (pointSize * scale).rounded()
        let faces = Self.faces(for: choice.family, size: size)
        fonts = faces.fonts
        usedFallback = faces.fallback
        let regular = fonts[0]

        // Cell width: the advance of "M" (every glyph of a monospaced font
        // has the same advance), rounded to whole pixels.
        var character: UniChar = 0x4D
        var glyph: CGGlyph = 0
        var advance = CGSize.zero
        if CTFontGetGlyphsForCharacters(regular, &character, &glyph, 1) {
            CTFontGetAdvancesForGlyphs(regular, .horizontal, &glyph, &advance, 1)
        }
        let width = advance.width > 0 ? advance.width : size * 0.6
        let ascent = CTFontGetAscent(regular)
        let descent = CTFontGetDescent(regular)
        let leading = CTFontGetLeading(regular)

        let cellWidthPx = max(1, Int(width.rounded()))
        let cellHeightPx = max(1, Int((ascent + descent + leading).rounded(.up)))
        // Centre the ascent+descent box vertically; the baseline is a whole pixel.
        let slack = CGFloat(cellHeightPx) - (ascent + descent)
        let baselinePx = max(0, Int((slack / 2 + descent).rounded()))
        metrics = CellMetrics(scale: scale, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx, baselinePx: baselinePx)

        lineThicknessPx = max(1, Int(CTFontGetUnderlineThickness(regular).rounded()))
        underlineOffsetPx = max(1, Int((-CTFontGetUnderlinePosition(regular)).rounded()))
        strikethroughOffsetPx = max(1, Int((CTFontGetXHeight(regular) / 2).rounded()))
    }

    func font(_ variant: Variant) -> CTFont { fonts[variant.rawValue] }

    // MARK: Faces

    /// Regular, bold, italic and bold italic for a `font_family` value (see `FontCatalog`).
    /// Bundled families and Menlo use their real faces; a family without an italic gets a
    /// slanted upright. Anything that cannot be found becomes the system monospaced font.
    private static func faces(for family: String, size: CGFloat) -> (fonts: [CTFont], fallback: Bool) {
        switch FontCatalog.resolve(family) {
        case .system:
            return (systemFaces(size: size), false)
        case .menlo:
            if let fonts = named(["Menlo-Regular", "Menlo-Bold", "Menlo-Italic", "Menlo-BoldItalic"], size: size) {
                return (fonts, false)
            }
        case .bundled(let bundled):
            _ = BundledFonts.registered
            if let fonts = named(bundled.faces, size: size) { return (fonts, false) }
        case .installed(let name):
            if let fonts = installedFaces(family: name, size: size) { return (fonts, false) }
        }
        return (systemFaces(size: size), true)
    }

    private static func systemFaces(size: CGFloat) -> [CTFont] {
        let regular = UIFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        let bold = UIFont.monospacedSystemFont(ofSize: size, weight: .bold) as CTFont
        return [regular, bold, italic(of: regular, size: size), italic(of: bold, size: size)]
    }

    /// Fonts by PostScript name, in `Variant` order. `nil` when the regular face does not
    /// exist; a missing bold or italic is derived from what there is.
    private static func named(_ names: [String], size: CGFloat) -> [CTFont]? {
        guard let regular = exact(names[0], size: size) else { return nil }
        let bold = exact(names[1], size: size) ?? derivedBold(of: regular, size: size)
        return [
            regular, bold,
            exact(names[2], size: size) ?? italic(of: regular, size: size),
            exact(names[3], size: size) ?? italic(of: bold, size: size),
        ]
    }

    /// `CTFontCreateWithName` answers an unknown name with some other font; only an exact
    /// PostScript-name match counts.
    private static func exact(_ postScriptName: String, size: CGFloat) -> CTFont? {
        let font = CTFontCreateWithName(postScriptName as CFString, size, nil)
        return (CTFontCopyPostScriptName(font) as String) == postScriptName ? font : nil
    }

    /// A family installed on the device (a hand-written `font_family`).
    private static func installedFaces(family: String, size: CGFloat) -> [CTFont]? {
        guard !family.isEmpty,
              let match = UIFont.familyNames.first(where: { $0.caseInsensitiveCompare(family) == .orderedSame })
        else { return nil }
        let base = UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: match]), size: size) as CTFont
        guard (CTFontCopyFamilyName(base) as String).caseInsensitiveCompare(match) == .orderedSame else { return nil }
        let bold = derivedBold(of: base, size: size)
        return [base, bold, italic(of: base, size: size), italic(of: bold, size: size)]
    }

    /// The family's bold face, or the font itself when it has none.
    private static func derivedBold(of font: CTFont, size: CGFloat) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitBold, .traitBold) ?? font
    }

    /// The italic face, or the upright face slanted when the family has none.
    private static func italic(of font: CTFont, size: CGFloat) -> CTFont {
        if let italic = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitItalic, .traitItalic) {
            return italic
        }
        var slant = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
        return CTFontCreateCopyWithAttributes(font, size, &slant, nil)
    }
}
#endif
