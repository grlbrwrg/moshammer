import Foundation
import MoshammerConfig
import TerminalCore

/// The decisions of text selection that do not need a view (ADR 0016): what a long press
/// does, which gestures a selection suppresses, what the copy menu offers, and the text of
/// the VoiceOver copy actions. Pure; `TerminalView+Selection` asks and acts.
public enum SelectionRules {
    // MARK: Long press

    public enum LongPress: Hashable, Sendable {
        /// Select the word under the finger and enter selection mode.
        case selectWord
        /// Run the gesture map's `long_press` action.
        case mappedAction
        case nothing
    }

    /// What a long press does when it is not on a link (a link shows its sheet first).
    ///
    /// - On text it selects the word, whatever the gesture map says: selection must work
    ///   without any setup, and a long press on a word means "this word" everywhere on iOS.
    /// - On a blank cell or a space the gesture map's `long_press` action runs, if there is
    ///   one. So `long_press = "paste"` still pastes from any empty spot.
    /// - While a selection exists (or selection was started from the ⋯ menu) the mapped
    ///   action is off: a long press only ever selects.
    public static func longPress(onText: Bool, hasMappedAction: Bool, isSelecting: Bool) -> LongPress {
        if onText { return .selectWord }
        if hasMappedAction, !isSelecting { return .mappedAction }
        return .nothing
    }

    /// Whether a viewport cell holds text a word selection can start from: a character
    /// that is not whitespace. The right half of a wide character counts as its character.
    public static func hasText(atColumn column: Int, in row: TerminalTextRow?) -> Bool {
        guard let row, let character = character(atColumn: column, in: row) else { return false }
        return !character.isWhitespace
    }

    static func character(atColumn column: Int, in row: TerminalTextRow) -> Character? {
        let characters = Array(row.text)
        var previous: (index: Int, column: Int)?
        for (index, cellColumn) in row.columns.enumerated() where index < characters.count {
            if cellColumn == column { return characters[index] }
            if cellColumn > column { break }
            previous = (index, cellColumn)
        }
        // Not the first column of any character: the right half of a wide one, if the
        // character before it starts exactly one column earlier and nothing sits here.
        if let previous, previous.column == column - 1, characters[previous.index].isWide {
            return characters[previous.index]
        }
        return nil
    }

    // MARK: Gestures while selecting

    /// Whether a gesture is ignored while a selection exists. Vertical drags keep scrolling
    /// (through the profile's scroll mode, so the wheel still reaches Zellij), taps and long
    /// presses are the selection's own; horizontal swipes, double taps and two-finger taps
    /// would run gesture-map actions (switch a tab, a session) by accident and are dropped.
    public static func suppresses(_ event: GestureEvent) -> Bool {
        switch event {
        case .swipe, .doubleTap, .twoFingerTap: true
        case .tap, .longPress, .scrollBegan, .scrollChanged, .scrollEnded: false
        }
    }

    // MARK: Auto-scroll

    /// Rows to scroll the local scrollback per tick while a selection drag rests near the
    /// top or bottom edge: -1 (older lines), 1, or 0.
    ///
    /// Only where a drag can reveal more text locally: the session's scroll mode is local
    /// scrollback, there is scrollback, and the viewport is not already at that end. In
    /// wheel and key modes the remote program scrolls, and a selection drag never sends it
    /// anything.
    public static func autoScrollStep(edge direction: Int, mode: TerminalScrollMode, scrollbar: TerminalScrollbar) -> Int {
        guard direction != 0, case .scrollback = mode, scrollbar.totalRows > scrollbar.visibleRows else { return 0 }
        if direction < 0 { return scrollbar.offset > 0 ? -1 : 0 }
        return scrollbar.isAtBottom ? 0 : 1
    }

    // MARK: Links

    /// The cells of a link as a selection ("Select text" in the link sheet): from the first
    /// cell of its first row to the last cell of its last row.
    public static func selection(for link: TerminalLink) -> TerminalSelection? {
        let segments = link.segments.filter { !$0.columns.isEmpty }.sorted { $0.row < $1.row }
        guard let first = segments.first, let last = segments.last else { return nil }
        return TerminalSelection(
            SelectionPoint(column: first.columns.lowerBound, row: first.row),
            SelectionPoint(column: last.columns.upperBound - 1, row: last.row))
    }

    public struct OpenableLink: Hashable, Sendable {
        public var url: String
        public var target: LinkOpenTarget

        public init(url: String, target: LinkOpenTarget) {
            self.url = url
            self.target = target
        }
    }

    /// The link the copy menu's "Open link" opens: the selected text, when all of it is one
    /// URL the link detector recognises and the link policy allows (http, https, mailto).
    /// `nil` for anything else, including a URL with text around it.
    public static func openableLink(in selectedText: String, mode: LinkOpenMode) -> OpenableLink? {
        let text = selectedText.trimmingWhitespace()
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let row = TerminalTextRow(row: 0, text: text, columns: Array(0..<text.count), wrapsToNextRow: false)
        let links = LinkDetector(joinsUnflaggedWraps: false).links(in: [row])
        guard links.count == 1, let link = links.first, link.segments.count == 1,
            link.segments[0].columns == 0..<text.count,
            let target = LinkOpenPolicy.explicitOpenTarget(url: link.url, mode: mode)
        else { return nil }
        return OpenableLink(url: link.url, target: target)
    }

    // MARK: Copy

    /// The toast after Copy; the same words as for an OSC 52 copy.
    public static func copiedToast(_ text: String) -> String {
        ClipboardGate.copiedToast(characterCount: text.count)
    }

    // MARK: VoiceOver (custom actions instead of drag selection)

    /// "Copy visible text": the viewport as text, with the selection's rules (soft-wrapped
    /// rows joined, other row ends as line breaks, trailing blanks dropped), without empty
    /// lines at either end. `nil` when the screen is blank.
    public static func visibleText(rows: [TerminalTextRow]) -> String? {
        var lines = logicalLines(rows)
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        while let first = lines.first, first.isEmpty { lines.removeFirst() }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// "Copy last line": the last line with text that begins at or above the cursor's row
    /// (the prompt line, or the output right above an empty prompt), soft wraps joined.
    /// Without a cursor on screen, or with nothing at or above it, the last line with text.
    public static func lastLine(rows: [TerminalTextRow], cursorRow: Int?) -> String? {
        var lines: [(firstRow: Int, text: String)] = []
        var current = ""
        var firstRow: Int?
        for row in rows {
            if firstRow == nil { firstRow = row.row }
            current += row.text
            if !row.wrapsToNextRow, let first = firstRow {
                lines.append((first, current.trimmingTrailingWhitespace()))
                current = ""
                firstRow = nil
            }
        }
        if let firstRow { lines.append((firstRow, current.trimmingTrailingWhitespace())) }
        let withText = lines.filter { !$0.text.trimmingWhitespace().isEmpty }
        if let cursorRow, let line = withText.last(where: { $0.firstRow <= cursorRow }) { return line.text }
        return withText.last?.text
    }

    /// The viewport's logical lines: rows joined across soft wraps, each without trailing
    /// blanks.
    static func logicalLines(_ rows: [TerminalTextRow]) -> [String] {
        var lines: [String] = []
        var current = ""
        var open = false
        for row in rows {
            current += row.text
            open = row.wrapsToNextRow
            if !open {
                lines.append(current.trimmingTrailingWhitespace())
                current = ""
            }
        }
        if open { lines.append(current.trimmingTrailingWhitespace()) }
        return lines
    }
}

/// The colour of the selection highlight (ADR 0016). The highlight is a translucent layer
/// above the text, so it is a colour plus an opacity, never opaque.
public struct SelectionTint: Hashable, Sendable {
    public var color: TerminalColor
    public var opacity: Double

    public init(color: TerminalColor, opacity: Double) {
        self.color = color
        self.opacity = opacity
    }

    /// Opacity of a theme's own `selection` colour.
    public static let themeOpacity = 0.45

    /// The theme's `selection` colour when it has one; otherwise a blue that is told apart
    /// from the theme's background: a light, saturated blue on dark themes and a deeper one
    /// on light themes (where a pale tint would vanish). The opacities are a compromise: a
    /// layer over the text pulls text and background towards the same colour, so a stronger
    /// tint costs legibility. With these, on every bundled theme the highlight differs from
    /// the background by a contrast ratio of at least 1.3, and selected text keeps a ratio
    /// of 4.5 or at least 60 % of what the theme itself has (Solarized starts below 5).
    public init(themeSelection: TerminalColor?, background: TerminalColor) {
        if let themeSelection {
            self.init(color: themeSelection, opacity: Self.themeOpacity)
        } else if Self.luminance(background) < 0.4 {
            self.init(color: TerminalColor(rgb: 0x3D8BFF), opacity: 0.30)
        } else {
            self.init(color: TerminalColor(rgb: 0x0A64E6), opacity: 0.22)
        }
    }

    /// The highlight as it appears over a colour (alpha blending in sRGB, as Core Animation
    /// composites it).
    public func blended(over base: TerminalColor) -> TerminalColor {
        func mix(_ top: UInt8, _ bottom: UInt8) -> UInt8 {
            UInt8((Double(top) * opacity + Double(bottom) * (1 - opacity)).rounded())
        }
        return TerminalColor(r: mix(color.r, base.r), g: mix(color.g, base.g), b: mix(color.b, base.b))
    }

    /// WCAG relative luminance, 0 (black) … 1 (white).
    public static func luminance(_ color: TerminalColor) -> Double {
        func linear(_ value: UInt8) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
    }

    /// WCAG contrast ratio of two colours, 1 … 21.
    public static func contrast(_ a: TerminalColor, _ b: TerminalColor) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

extension Character {
    /// Takes two columns in a terminal (East Asian wide, emoji presentation). Only used to
    /// attribute the right half of a wide cell to its character; the engine decides widths.
    fileprivate var isWide: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        if unicodeScalars.count > 1 { return true }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
            0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD:
            return true
        default:
            return scalar.properties.isEmojiPresentation
        }
    }
}

extension String {
    fileprivate func trimmingTrailingWhitespace() -> String {
        var result = Substring(self)
        while let last = result.last, last.isWhitespace { result.removeLast() }
        return String(result)
    }

    fileprivate func trimmingWhitespace() -> String {
        var result = Substring(trimmingTrailingWhitespace())
        while let first = result.first, first.isWhitespace { result.removeFirst() }
        return String(result)
    }
}
