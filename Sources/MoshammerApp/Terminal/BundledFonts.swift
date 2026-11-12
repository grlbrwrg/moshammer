#if canImport(UIKit)
import CoreText
import Foundation
import MoshammerConfig

/// Registers the font files shipped in the app bundle (Support/Fonts → bundle root, ADR 0013)
/// with CoreText, once per process.
///
/// Registration is lazy: the first `TerminalFontSet` (or the font picker) asks for it. That is
/// before any terminal row is drawn, and needs no `UIAppFonts` list in Info.plist to keep in
/// sync with the files.
enum BundledFonts {
    /// Touch this before creating a bundled font by name.
    static let registered: Void = {
        for url in fontURLs() {
            // Fails harmlessly when the font is already registered.
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }()

    /// The files `FontCatalog` names, in the bundle root or in a `Fonts` folder.
    private static func fontURLs() -> [URL] {
        let bundle = Bundle.main
        return FontCatalog.bundled.flatMap(\.files).compactMap { file in
            let name = (file as NSString).deletingPathExtension
            let ext = (file as NSString).pathExtension
            return bundle.url(forResource: name, withExtension: ext)
                ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Fonts")
        }
    }
}
#endif
