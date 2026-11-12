/// The terminal emulation core: a VT parser and screen model that turns the
/// byte stream of a remote pty into a grid of styled cells, and turns user
/// input (keys, mouse, paste, focus) into the bytes the remote program expects.
///
/// ## Isolation model
///
/// A `TerminalEngine` is `Sendable` and every member may be called from any
/// thread or task. Implementations serialize access internally with a lock.
/// All calls are synchronous and never suspend.
///
/// This was chosen over an actor or a caller-confined non-`Sendable` class
/// because the two users of an engine live in different places and neither can
/// move:
///
/// - Bytes arrive on a network task and should be parsed there, so that a
///   burst of output never runs on the main thread.
/// - Rendering happens on the main thread in a display-link callback, which is
///   synchronous. It cannot `await` an actor, and it must not be queued behind
///   an arbitrary amount of parsing.
///
/// A caller-confined class would force both onto one executor (parsing on the
/// main thread, or rendering off it). An actor would turn every frame and every
/// key press into an `await`. With a lock, the main thread waits at most for
/// one bounded chunk of parsing (see `feed(_:)`), and takes the lock only to
/// copy the changed rows into a ``TerminalRenderState``. Everything the
/// renderer reads afterwards comes from that copy and needs no lock.
///
/// ## Events
///
/// Things the terminal wants the host to do (write a reply to the pty, change
/// the title, ring the bell, set the clipboard) are delivered to the handler
/// set with `setEventHandler(_:)`. The handler is called synchronously on the
/// thread that made the call that produced the event (`feed` or `resize`),
/// after the engine has released its lock, so the handler may call back into
/// the engine. Events from one call are delivered in order.
///
/// Clipboard *read* requests (OSC 52 with a `?` payload, Kitty clipboard
/// reads) are never honoured and produce no event and no clipboard contents.
public protocol TerminalEngine: AnyObject, Sendable {
    // MARK: Events

    /// Sets or removes the event handler. The engine keeps a strong reference
    /// to the closure, so capture the engine's owner weakly.
    func setEventHandler(_ handler: (@Sendable (TerminalEvent) -> Void)?)

    // MARK: Output from the remote program

    /// Parses bytes received from the pty.
    ///
    /// Large buffers are processed in bounded chunks and the lock is released
    /// between chunks, so a renderer on another thread is never blocked for
    /// longer than one chunk.
    func feed(_ bytes: UnsafeRawBufferPointer)

    // MARK: Geometry

    /// The grid size in cells.
    var size: TerminalSize { get }

    /// Resizes the grid, reflowing soft-wrapped lines. The cell size in
    /// pixels is used for pixel mouse reports and size reports. Ends a
    /// synchronized-output render hold.
    func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) throws(TerminalEngineError)

    // MARK: Rendering

    /// Creates a render state bound to this engine. A render state is not
    /// `Sendable`: create it and use it on the thread that draws.
    func makeRenderState() throws(TerminalEngineError) -> any TerminalRenderState

    /// True while the remote program holds rendering with synchronized output
    /// (DEC mode 2026) and the hold is younger than the engine's timeout.
    var isRenderHeld: Bool { get }

    // MARK: Theme

    /// Sets the theme's default foreground, background and cursor colours.
    /// Until this is called the defaults are white on black. A `nil` cursor
    /// colour means "no explicit colour": draw the cursor with the foreground.
    func setDefaultColors(foreground: TerminalColor, background: TerminalColor, cursor: TerminalColor?)

    /// Sets the default 256-colour palette. Pass exactly 256 colours, or `nil`
    /// for the built-in palette.
    func setPalette(_ palette: [TerminalColor]?) throws(TerminalEngineError)

    // MARK: Local scrollback

    /// Scrolls the viewport by a number of rows. Negative is up (into
    /// history). Clamped at both ends.
    func scrollViewport(byRows delta: Int)
    /// Scrolls the viewport to the oldest row of scrollback.
    func scrollViewportToTop()
    /// Scrolls the viewport back to the live screen.
    func scrollViewportToBottom()
    /// Scrollbar metrics. Poll once per frame; there is no change event.
    var scrollbar: TerminalScrollbar { get }

    // MARK: State queries

    /// The terminal modes other subsystems need, read in one step.
    var modes: TerminalModes { get }
    /// The title set by the remote program (OSC 0 / OSC 2), or "".
    var title: String { get }
    /// The cursor position on the live screen (not the viewport), 0-based.
    var cursorPosition: TerminalPosition { get }

    /// The OSC 8 hyperlink target of the cell at a viewport position, or `nil`
    /// if the cell has none. Reads the live terminal, which may be newer than
    /// the last render state update.
    func hyperlinkURI(atViewportColumn column: Int, row: Int) -> String?

    /// The text of a range of viewport rows, for URL detection. Rows outside
    /// the viewport are skipped.
    func text(inViewportRows rows: Range<Int>) -> [TerminalTextRow]

    // MARK: Selection (local; ADR 0016)

    // A selection is two cells of the active screen that the engine tracks: when output
    // scrolls the screen, the selection moves with its text (into the scrollback too). It is
    // local to the app: nothing here is ever sent to the remote program, and the engine's
    // render state does not know about it (so selecting never redraws a row).
    //
    // The engine drops the selection by itself when the grid is resized, when the program
    // switches between the primary and the alternate screen, and when the text it was
    // anchored to is gone (scrolled out of the scrollback, erased with the screen). Text
    // that is merely overwritten in place (a full-screen program repainting) leaves the
    // selection on the same cells: `selectedText()` is whatever those cells show now.
    //
    // Positions are viewport cells; see ``SelectionPoint`` for rows outside the viewport.

    /// Selects the word under a viewport cell and remembers it as the anchor of
    /// `extendSelection`. Words follow libghostty's boundaries (whitespace, quotes,
    /// brackets, `:;,|$` and the box-drawing bar end a word; `/ . - _ ~ = @ %` do not, so
    /// paths and `foo-bar_baz` are one word) and continue over soft wraps. A wide character
    /// is selected whole. `false` (and no change) when the cell is blank.
    @discardableResult
    func selectWord(atViewportColumn column: Int, row: Int) -> Bool

    /// Selects a range of cells and remembers it as the anchor of `extendSelection`.
    /// Columns are clamped to the grid, rows to the screen with its scrollback.
    @discardableResult
    func setSelection(_ selection: TerminalSelection) -> Bool

    /// Grows the anchor (the word, range or line selected last) to reach a viewport cell:
    /// the long-press drag. `false` when there is no selection.
    @discardableResult
    func extendSelection(toViewportColumn column: Int, row: Int) -> Bool

    /// Moves one end of the selection to a viewport cell (a handle drag). Dragging an end
    /// past the other swaps them; the result is the end the dragged point now is. `nil`
    /// when there is no selection.
    @discardableResult
    func moveSelection(_ end: SelectionEnd, toViewportColumn column: Int, row: Int) -> SelectionEnd?

    /// Replaces the selection by the whole line its start is on: all rows of a soft-wrapped
    /// line, without leading and trailing blanks. `false` when there is no selection or the
    /// line is blank.
    @discardableResult
    func selectLineOfSelection() -> Bool

    func clearSelection()

    /// The selection in viewport cells, ends in reading order, or `nil`. A wide character
    /// at the end is covered in full. Cheap enough to poll once per drawn frame.
    var selection: TerminalSelection? { get }

    /// The selected text: soft-wrapped rows are joined without a line break, every other
    /// row end is `"\n"`, blanks at the end of a row are dropped. `nil` without a
    /// selection; `""` when the selected cells are blank. Terminal content: never log it.
    func selectedText() -> String?

    // MARK: Input encoding

    /// Encodes a key press for the terminal's current modes (application
    /// cursor keys, Kitty keyboard protocol, ...). `nil` when the key produces
    /// no bytes.
    func encodeKey(_ event: KeyEvent) -> [UInt8]?

    /// Encodes a mouse event. `nil` when mouse reporting is off or the current
    /// tracking mode does not report this event.
    func encodeMouse(_ event: MouseEvent) -> [UInt8]?

    /// Encodes text for pasting: wrapped in bracketed-paste markers when the
    /// program enabled mode 2004, otherwise with newlines turned into carriage
    /// returns. Control bytes that could end the paste early are replaced.
    func encodePaste(_ text: String) -> [UInt8]

    /// Encodes a focus change. `nil` unless the program enabled focus events
    /// (mode 1004).
    func encodeFocus(_ focused: Bool) -> [UInt8]?
}

extension TerminalEngine {
    /// Parses bytes received from the pty. Accepts `[UInt8]`, `ArraySlice`,
    /// `Data` and any other byte sequence; contiguous ones are not copied.
    public func feed(_ bytes: some Sequence<UInt8>) {
        let done: Void? = bytes.withContiguousStorageIfAvailable { buffer in
            self.feed(UnsafeRawBufferPointer(buffer))
        }
        if done == nil {
            Array(bytes).withUnsafeBytes { self.feed($0) }
        }
    }

    /// Parses UTF-8 text received from the pty.
    public func feed(_ text: String) {
        var text = text
        text.withUTF8 { self.feed(UnsafeRawBufferPointer($0)) }
    }

    /// Whether pasting `text` could run a command without the user pressing
    /// Enter: it contains a line terminator or the bracketed-paste end marker.
    /// This is the conservative check, independent of terminal modes; inside a
    /// bracketed paste (see `TerminalModes.bracketedPaste`) line terminators
    /// are harmless. Ask the user before pasting unsafe text.
    public static func isPasteSafe(_ text: String) -> Bool {
        GhosttyTerminalEngine.pasteIsSafe(text)
    }
}

// MARK: - Errors

public enum TerminalEngineError: Error, Equatable, Sendable {
    /// A size of zero, or more than 65535 columns or rows.
    case invalidSize
    /// An argument was rejected (for example a palette that is not 256 colours).
    case invalidValue
    case outOfMemory
    /// Any other libghostty-vt result code.
    case engineFailure(code: Int32)
}

// MARK: - Events

public enum TerminalEvent: Equatable, Sendable {
    /// Bytes the terminal wants written to the pty: replies to device status
    /// reports, device attributes, mode queries and the like.
    case ptyWrite([UInt8])
    /// The remote program changed the title (OSC 0 / OSC 2).
    case titleChanged(String)
    /// BEL.
    case bell
    /// The remote program asks to set the clipboard (OSC 52). Policy (allow,
    /// ask, size limits) is the host's.
    case clipboardWrite(TerminalClipboardWrite)
}

public struct TerminalClipboardWrite: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        /// The system clipboard (OSC 52 `c`).
        case clipboard
        /// The selection clipboard (OSC 52 `s`).
        case selection
        /// The primary selection (OSC 52 `p`).
        case primary
    }

    public var target: Target
    /// The decoded payload, or `nil` when the program asked to clear the
    /// clipboard.
    public var payload: [UInt8]?

    public init(target: Target, payload: [UInt8]?) {
        self.target = target
        self.payload = payload
    }

    /// The payload as text, or `nil` for a clear request.
    public var text: String? { payload.map { String(decoding: $0, as: UTF8.self) } }
}

/// The payload is what a remote program wants on the clipboard: terminal content
/// (CLAUDE.md: never logged). Its description, debug description and mirror show the size
/// only, so the bytes cannot reach a log through `print`, string interpolation or `dump`,
/// also not as part of a `TerminalEvent`.
extension TerminalClipboardWrite: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        let size = payload.map { "\($0.count) bytes" } ?? "clear"
        return "TerminalClipboardWrite(\(target), payload: <redacted, \(size)>)"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

// MARK: - Geometry

public struct TerminalSize: Equatable, Sendable {
    public var cols: Int
    public var rows: Int

    public init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }
}

public struct TerminalPosition: Equatable, Sendable {
    public var column: Int
    public var row: Int

    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }
}

public struct TerminalScrollbar: Equatable, Sendable {
    /// Rows in the scrollable area: scrollback plus the live screen.
    public var totalRows: Int
    /// The row at the top of the viewport, counted from the oldest row.
    public var offset: Int
    /// Rows visible in the viewport.
    public var visibleRows: Int

    public init(totalRows: Int, offset: Int, visibleRows: Int) {
        self.totalRows = totalRows
        self.offset = offset
        self.visibleRows = visibleRows
    }

    /// Whether the viewport shows the live screen.
    public var isAtBottom: Bool { offset + visibleRows >= totalRows }
}

// MARK: - Colours

public struct TerminalColor: Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// From `0xRRGGBB`.
    public init(rgb: UInt32) {
        self.init(r: UInt8((rgb >> 16) & 0xFF), g: UInt8((rgb >> 8) & 0xFF), b: UInt8(rgb & 0xFF))
    }
}

// MARK: - Modes

public struct TerminalModes: Equatable, Sendable {
    public enum MouseTracking: Equatable, Sendable {
        /// Mouse reporting is off.
        case none
        /// Mode 9: button presses only.
        case x10
        /// Mode 1000: presses and releases.
        case normal
        /// Mode 1002: presses, releases, and motion while a button is down.
        case button
        /// Mode 1003: all motion.
        case any
    }

    public enum MouseFormat: Equatable, Sendable {
        case x10
        /// Mode 1005.
        case utf8
        /// Mode 1006.
        case sgr
        /// Mode 1015.
        case urxvt
        /// Mode 1016.
        case sgrPixels
    }

    public struct KittyKeyboardFlags: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let disambiguate = KittyKeyboardFlags(rawValue: 1 << 0)
        public static let reportEvents = KittyKeyboardFlags(rawValue: 1 << 1)
        public static let reportAlternates = KittyKeyboardFlags(rawValue: 1 << 2)
        public static let reportAll = KittyKeyboardFlags(rawValue: 1 << 3)
        public static let reportAssociated = KittyKeyboardFlags(rawValue: 1 << 4)
    }

    /// DEC mode 2026. The program is in the middle of a frame.
    public var synchronizedOutput = false
    /// DEC mode 2004.
    public var bracketedPaste = false
    /// DECCKM, DEC mode 1.
    public var applicationCursorKeys = false
    public var mouseTracking = MouseTracking.none
    public var mouseFormat = MouseFormat.x10
    /// The alternate screen is active (full-screen programs). It has no
    /// scrollback.
    public var alternateScreen = false
    /// DEC mode 1004.
    public var focusEvents = false
    /// Kitty keyboard protocol flags; empty when the protocol is off.
    public var kittyKeyboardFlags = KittyKeyboardFlags()

    public init() {}
}

// MARK: - Text extraction

/// The text of one grid row.
public struct TerminalTextRow: Equatable, Sendable {
    /// The viewport row.
    public var row: Int
    /// The row's text. Empty cells inside the text are spaces; trailing empty
    /// cells are dropped. Each cell contributes one `Character`.
    public var text: String
    /// The grid column of each `Character` of `text`. A wide character has
    /// the column of its left half.
    public var columns: [Int]
    /// The row ended because the line was soft-wrapped, so the next row
    /// continues the same logical line.
    public var wrapsToNextRow: Bool

    public init(row: Int, text: String, columns: [Int], wrapsToNextRow: Bool) {
        self.row = row
        self.text = text
        self.columns = columns
        self.wrapsToNextRow = wrapsToNextRow
    }
}
