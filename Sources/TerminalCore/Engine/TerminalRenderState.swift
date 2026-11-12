/// A copy of everything needed to draw one frame of a ``TerminalEngine``: the
/// viewport rows and cells, the cursor, and the colours.
///
/// A render state is **not** `Sendable`. Create it on the thread that draws
/// (the main thread for the display link) and use it only there. `update()`
/// takes the engine's lock briefly to copy what changed; everything read
/// afterwards comes from the copy and never touches the engine.
///
/// A frame:
///
/// ```swift
/// guard renderState.update() == .updated, renderState.dirty != .none else { return }
/// renderState.forEachRow(dirtyOnly: renderState.dirty == .partial) { row in draw(row) }
/// drawCursor(renderState.cursor)
/// renderState.markClean()
/// ```
public protocol TerminalRenderState: AnyObject {
    /// Copies the engine's current viewport into this render state and
    /// accumulates what changed since the last `markClean()`.
    ///
    /// With `honoringRenderHold` (the default) nothing is copied while the
    /// remote program holds rendering with synchronized output (mode 2026),
    /// and the result is `.held`: keep showing the previous frame.
    @discardableResult
    func update(honoringRenderHold: Bool) -> TerminalRenderUpdate

    /// What needs redrawing since the last `markClean()`.
    var dirty: TerminalDirtyState { get }

    /// The viewport size at the last update.
    var size: TerminalSize { get }

    /// Colours at the last update.
    var colors: TerminalRenderColors { get }

    /// The cursor at the last update.
    var cursor: TerminalCursor { get }

    /// Visits viewport rows from top to bottom. With `dirtyOnly`, visits only
    /// rows that need redrawing (all rows when `dirty` is `.full`, none when it
    /// is `.none`). The row passed to `body` reuses its storage between calls;
    /// copy it if it must outlive the call.
    func forEachRow(dirtyOnly: Bool, _ body: (TerminalRenderRow) -> Void)

    /// Marks everything as drawn. Call after a complete frame.
    func markClean()
}

extension TerminalRenderState {
    @discardableResult
    public func update() -> TerminalRenderUpdate { update(honoringRenderHold: true) }

    /// All viewport rows, copied. Convenient for tests and one-off reads; a
    /// renderer should use `forEachRow`.
    public func rows() -> [TerminalRenderRow] {
        var result: [TerminalRenderRow] = []
        forEachRow(dirtyOnly: false) { result.append($0) }
        return result
    }

    /// The viewport rows that currently need redrawing.
    public func dirtyRowIndices() -> [Int] {
        var result: [Int] = []
        forEachRow(dirtyOnly: true) { result.append($0.y) }
        return result
    }
}

public enum TerminalRenderUpdate: Equatable, Sendable {
    /// The render state now reflects the engine.
    case updated
    /// The program holds rendering (synchronized output); nothing was copied.
    case held
}

public enum TerminalDirtyState: Equatable, Sendable {
    /// Nothing changed; skip the frame.
    case none
    /// Some rows changed; redraw the rows `forEachRow(dirtyOnly: true)` visits.
    case partial
    /// Global state changed (size, colours, screen switch, scroll): redraw
    /// everything.
    case full
}

public struct TerminalRenderColors: Equatable, Sendable {
    /// Default foreground, for cells whose `foreground` is `nil`.
    public var foreground: TerminalColor
    /// Default background, for cells whose `background` is `nil`.
    public var background: TerminalColor
    /// The cursor colour, when the theme or the program set one.
    public var cursor: TerminalColor?
    /// The 256-colour palette.
    public var palette: [TerminalColor]

    public init(
        foreground: TerminalColor, background: TerminalColor, cursor: TerminalColor?, palette: [TerminalColor]
    ) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.palette = palette
    }
}

public struct TerminalCursor: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case block
        case hollowBlock
        case bar
        case underline
    }

    /// The cursor's viewport position, or `nil` when it is scrolled out of
    /// the viewport.
    public var position: TerminalPosition?
    /// The cursor sits on the right half of a wide character.
    public var isOnWideTail: Bool
    public var style: Style
    /// DECTCEM (mode 25). Draw the cursor only when this is true and
    /// `position` is not `nil`.
    public var isVisible: Bool
    public var isBlinking: Bool

    public init(
        position: TerminalPosition?, isOnWideTail: Bool, style: Style, isVisible: Bool, isBlinking: Bool
    ) {
        self.position = position
        self.isOnWideTail = isOnWideTail
        self.style = style
        self.isVisible = isVisible
        self.isBlinking = isBlinking
    }
}

public struct TerminalRenderRow: Equatable, Sendable {
    /// The viewport row, 0 at the top.
    public var y: Int
    /// The row changed since the last `markClean()`.
    public var isDirty: Bool
    /// The line continues on the next row (soft wrap).
    public var wrapsToNextRow: Bool
    /// One entry per column.
    public var cells: [TerminalCell]

    public init(y: Int, isDirty: Bool, wrapsToNextRow: Bool, cells: [TerminalCell]) {
        self.y = y
        self.isDirty = isDirty
        self.wrapsToNextRow = wrapsToNextRow
        self.cells = cells
    }

    /// The row's text with empty cells as spaces and trailing blanks removed.
    public var text: String {
        var result = ""
        var pendingBlanks = 0
        for cell in cells {
            if cell.text.isEmpty {
                if cell.width == .narrow { pendingBlanks += 1 }
            } else {
                if pendingBlanks > 0 {
                    result.append(String(repeating: " ", count: pendingBlanks))
                    pendingBlanks = 0
                }
                result.append(cell.text)
            }
        }
        return result
    }
}

public struct TerminalCell: Equatable, Sendable {
    public enum Width: Equatable, Sendable {
        /// One column.
        case narrow
        /// The left half of a two-column character; it carries the text.
        case wide
        /// The right half of a two-column character; draw nothing.
        case spacerTail
        /// Padding at the end of a row because a wide character did not fit
        /// and wrapped; draw nothing.
        case spacerHead
    }

    public enum Underline: Equatable, Sendable {
        case none
        case single
        case double
        case curly
        case dotted
        case dashed
    }

    public struct Attributes: OptionSet, Hashable, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }

        public static let bold = Attributes(rawValue: 1 << 0)
        public static let italic = Attributes(rawValue: 1 << 1)
        public static let faint = Attributes(rawValue: 1 << 2)
        public static let blink = Attributes(rawValue: 1 << 3)
        /// Swap foreground and background when drawing. The colours in the
        /// cell are *not* swapped.
        public static let inverse = Attributes(rawValue: 1 << 4)
        /// Draw the background but not the text.
        public static let invisible = Attributes(rawValue: 1 << 5)
        public static let strikethrough = Attributes(rawValue: 1 << 6)
        public static let overline = Attributes(rawValue: 1 << 7)
        /// The cell is part of an OSC 8 hyperlink. Get the target with
        /// `TerminalEngine.hyperlinkURI(atViewportColumn:row:)`.
        public static let hyperlink = Attributes(rawValue: 1 << 8)
    }

    /// The cell's grapheme cluster. Empty for a blank cell and for spacers.
    public var text: String
    public var width: Width
    /// The resolved foreground (palette indices already looked up), or `nil`
    /// for the default foreground. Bold-as-bright is not applied.
    public var foreground: TerminalColor?
    /// The resolved background, or `nil` for the default background.
    public var background: TerminalColor?
    /// The underline colour, or `nil` to use the foreground.
    public var underlineColor: TerminalColor?
    public var underline: Underline
    public var attributes: Attributes

    public init(
        text: String = "",
        width: Width = .narrow,
        foreground: TerminalColor? = nil,
        background: TerminalColor? = nil,
        underlineColor: TerminalColor? = nil,
        underline: Underline = .none,
        attributes: Attributes = []
    ) {
        self.text = text
        self.width = width
        self.foreground = foreground
        self.background = background
        self.underlineColor = underlineColor
        self.underline = underline
        self.attributes = attributes
    }

    /// The cluster's scalars, for font fallback decisions.
    public var scalars: String.UnicodeScalarView { text.unicodeScalars }
    public var hasHyperlink: Bool { attributes.contains(.hyperlink) }
}
