import MoshammerConfig
import TerminalCore

/// A config theme's colours as engine colours. `nil` parts keep the engine's defaults.
public struct TerminalThemeColors: Hashable, Sendable {
    public var foreground: TerminalColor
    public var background: TerminalColor
    public var cursor: TerminalColor?
    /// The theme's own selection highlight colour (`selection`), if it has one.
    public var selection: TerminalColor?
    /// ANSI colours 0–15, or `nil` when the theme's palette is unusable.
    public var palette: [TerminalColor]?

    /// `nil` when the theme has no valid foreground or background.
    public init?(theme: Theme) {
        guard let foreground = Self.color(theme.foreground), let background = Self.color(theme.background) else {
            return nil
        }
        self.foreground = foreground
        self.background = background
        cursor = Self.color(theme.cursor)
        selection = theme.selection.flatMap(Self.color)
        let palette = theme.palette.compactMap(Self.color)
        self.palette = palette.count == 16 && theme.palette.count == 16 ? palette : nil
    }

    /// The 256-colour palette the engine takes: the theme's 16, then the standard xterm colour
    /// cube (16–231) and grey ramp (232–255). `nil` without a usable theme palette.
    public var palette256: [TerminalColor]? {
        guard let palette, palette.count == 16 else { return nil }
        var result = palette
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        for r in levels { for g in levels { for b in levels { result.append(TerminalColor(r: r, g: g, b: b)) } } }
        for step in 0..<24 {
            let v = UInt8(8 + step * 10)
            result.append(TerminalColor(r: v, g: v, b: v))
        }
        return result
    }

    /// The highlight a selection is drawn with on this theme.
    public var selectionTint: SelectionTint {
        SelectionTint(themeSelection: selection, background: background)
    }

    private static func color(_ hex: String) -> TerminalColor? {
        RGBColor(hex: hex).map { TerminalColor(r: $0.red, g: $0.green, b: $0.blue) }
    }
}
