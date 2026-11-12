import CGhosttyVT
import Synchronization

/// ``TerminalEngine`` on top of libghostty-vt (ADR 0001).
///
/// ## Isolation
///
/// libghostty-vt terminals are not thread-safe. This class owns the terminal
/// and its encoders inside a `Mutex`, and every public member takes the lock
/// for the duration of one bounded operation. That makes the class `Sendable`
/// with a fully synchronous API; see ``TerminalEngine`` for why this was
/// preferred to an actor or a caller-confined class.
///
/// The intended use:
///
/// - The network task calls `feed(_:)`. Parsing runs on that task. `feed`
///   takes the lock per 64 KiB chunk, so another thread waits for at most one
///   chunk (well under a millisecond).
/// - The main thread owns a ``GhosttyTerminalRenderState`` and calls its
///   `update()` once per display-link tick. That takes the lock only for
///   libghostty's `begin_update` phase, which copies the rows that changed.
///   Reading rows and cells afterwards touches only the render state.
/// - Input encoding (`encodeKey` and friends) takes the lock to read the
///   terminal's modes, so it can be called from the main thread directly.
///
/// ## Memory
///
/// The C handles are owned by a private `Core` object and freed in its
/// `deinit`. libghostty callbacks get an unretained pointer to the `Core` as
/// userdata; they only run inside calls the `Core` itself makes into the
/// library, so the pointer is always valid. The engine holds no reference to
/// its render states, and the event handler is the only closure it retains.
///
/// ## Defaults that differ from a bare libghostty-vt terminal
///
/// - Grapheme clustering (mode 2027) is on, so emoji ZWJ sequences and flags
///   occupy one two-column cell, as in Ghostty itself.
/// - Clipboard reads are never answered: no clipboard-read callback is
///   installed, so OSC 52 `?` queries are dropped by the library.
public final class GhosttyTerminalEngine: TerminalEngine {
    /// `Core` is not `Sendable`; the mutex around this box is what makes
    /// sharing it safe.
    private struct CoreBox: @unchecked Sendable {
        let core: Core
    }

    private let box: Mutex<CoreBox>

    /// How many bytes `feed` parses per lock acquisition.
    static let feedChunkSize = 64 * 1024

    /// - Parameters:
    ///   - scrollbackLimit: Lines of scrollback to keep on the primary
    ///     screen. Zero disables scrollback. libghostty frees history in whole
    ///     pages, so somewhat more than this is kept.
    ///   - renderHoldTimeout: How long a synchronized-output hold (mode 2026)
    ///     is honoured before rendering resumes anyway, so a program that dies
    ///     mid-frame cannot freeze the screen.
    ///   - clipboardWriteMaxBytes: The most decoded bytes one Kitty clipboard
    ///     (OSC 5522) write may buffer before it is refused (the library's
    ///     default is 64 MiB). OSC 52 writes are not covered by this: the
    ///     library bounds them by its maximum escape sequence length, and the
    ///     host applies its own limit to the event (`ClipboardGate`).
    public init(
        cols: Int,
        rows: Int,
        scrollbackLimit: Int = 10_000,
        renderHoldTimeout: Duration = .seconds(1),
        clipboardWriteMaxBytes: Int = GhosttyTerminalEngine.defaultClipboardWriteMaxBytes
    ) throws(TerminalEngineError) {
        let core = try Core(
            cols: cols, rows: rows, scrollbackLimit: scrollbackLimit, renderHoldTimeout: renderHoldTimeout,
            clipboardWriteMaxBytes: clipboardWriteMaxBytes)
        box = Mutex(CoreBox(core: core))
    }

    /// 1 MiB, the same as the host's limit for clipboard text.
    public static let defaultClipboardWriteMaxBytes = 1 << 20

    /// The limit in effect for Kitty clipboard writes, read back from the library.
    public var clipboardWriteMaxBytes: Int {
        withCore { core in
            var bytes = 0
            _ = ghostty_terminal_get(core.terminal, GHOSTTY_TERMINAL_DATA_CLIPBOARD_WRITE_MAX_BYTES, &bytes)
            return bytes
        }
    }

    /// Runs `body` with exclusive access to the terminal.
    func withCore<R: Sendable>(_ body: (Core) -> R) -> R {
        box.withLock { body($0.core) }
    }

    /// Runs `body`, then delivers the events it produced after the lock is
    /// released.
    private func withCoreDeliveringEvents<R: Sendable>(_ body: (Core) -> R) -> R {
        let (result, events, handler) = withCore { core in
            let result = body(core)
            return (result, core.takeEvents(), core.eventHandler)
        }
        if let handler {
            for event in events { handler(event) }
        }
        return result
    }

    // MARK: Events

    public func setEventHandler(_ handler: (@Sendable (TerminalEvent) -> Void)?) {
        withCore { $0.eventHandler = handler }
    }

    // MARK: Output from the remote program

    public func feed(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let count = min(Self.feedChunkSize, bytes.count - offset)
            let chunk = (base + offset).assumingMemoryBound(to: UInt8.self)
            withCoreDeliveringEvents { core in
                ghostty_terminal_vt_write(core.terminal, chunk, count)
                core.selectionAfterOutput()
            }
            offset += count
        }
    }

    // MARK: Geometry

    public var size: TerminalSize {
        withCore { TerminalSize(cols: $0.cols, rows: $0.rows) }
    }

    public func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) throws(TerminalEngineError) {
        let error = withCoreDeliveringEvents { core in
            core.resize(cols: cols, rows: rows, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx)
        }
        if let error { throw error }
    }

    // MARK: Rendering

    public func makeRenderState() throws(TerminalEngineError) -> any TerminalRenderState {
        try GhosttyTerminalRenderState(engine: self)
    }

    public var isRenderHeld: Bool {
        withCore { $0.isRenderHeld(now: .now) }
    }

    // MARK: Theme

    public func setDefaultColors(foreground: TerminalColor, background: TerminalColor, cursor: TerminalColor?) {
        withCore { core in
            core.setColor(GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, foreground)
            core.setColor(GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, background)
            core.setColor(GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, cursor)
        }
    }

    public func setPalette(_ palette: [TerminalColor]?) throws(TerminalEngineError) {
        guard let palette else {
            withCore { _ = ghostty_terminal_set($0.terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil) }
            return
        }
        guard palette.count == 256 else { throw .invalidValue }
        let colors = palette.map { GhosttyColorRgb(r: $0.r, g: $0.g, b: $0.b) }
        let result = withCore { core in
            colors.withUnsafeBufferPointer {
                ghostty_terminal_set(core.terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, $0.baseAddress)
            }
        }
        if let error = TerminalEngineError(result) { throw error }
    }

    // MARK: Local scrollback

    public func scrollViewport(byRows delta: Int) {
        guard delta != 0 else { return }
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA
        behavior.value.delta = delta
        withCore { _ = ghostty_terminal_scroll_viewport($0.terminal, behavior) }
    }

    public func scrollViewportToTop() {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP
        withCore { _ = ghostty_terminal_scroll_viewport($0.terminal, behavior) }
    }

    public func scrollViewportToBottom() {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM
        withCore { _ = ghostty_terminal_scroll_viewport($0.terminal, behavior) }
    }

    public var scrollbar: TerminalScrollbar {
        withCore { core in
            var raw = GhosttyTerminalScrollbar()
            guard ghostty_terminal_get(core.terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &raw) == GHOSTTY_SUCCESS
            else { return TerminalScrollbar(totalRows: core.rows, offset: 0, visibleRows: core.rows) }
            return TerminalScrollbar(
                totalRows: Int(clamping: raw.total), offset: Int(clamping: raw.offset),
                visibleRows: Int(clamping: raw.len))
        }
    }

    // MARK: State queries

    public var modes: TerminalModes {
        withCore { $0.modes() }
    }

    public var title: String {
        withCore { $0.title() }
    }

    public var cursorPosition: TerminalPosition {
        withCore { core in
            var x: UInt16 = 0
            var y: UInt16 = 0
            _ = ghostty_terminal_get(core.terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)
            _ = ghostty_terminal_get(core.terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y)
            return TerminalPosition(column: Int(x), row: Int(y))
        }
    }

    public func hyperlinkURI(atViewportColumn column: Int, row: Int) -> String? {
        withCore { $0.hyperlinkURI(column: column, row: row) }
    }

    public func text(inViewportRows rows: Range<Int>) -> [TerminalTextRow] {
        withCore { $0.text(inViewportRows: rows) }
    }

    // MARK: Selection (GhosttyTerminalEngine+Selection.swift)

    @discardableResult
    public func selectWord(atViewportColumn column: Int, row: Int) -> Bool {
        withCore { $0.selectWord(column: column, row: row) }
    }

    @discardableResult
    public func setSelection(_ selection: TerminalSelection) -> Bool {
        withCore { $0.setSelection(viewport: selection) }
    }

    @discardableResult
    public func extendSelection(toViewportColumn column: Int, row: Int) -> Bool {
        withCore { $0.extendSelection(column: column, row: row) }
    }

    @discardableResult
    public func moveSelection(_ end: SelectionEnd, toViewportColumn column: Int, row: Int) -> SelectionEnd? {
        withCore { $0.moveSelection(end, column: column, row: row) }
    }

    @discardableResult
    public func selectLineOfSelection() -> Bool {
        withCore { $0.selectLineOfSelection() }
    }

    public func clearSelection() {
        withCore { $0.clearSelection() }
    }

    public var selection: TerminalSelection? {
        withCore { $0.viewportSelection() }
    }

    public func selectedText() -> String? {
        withCore { $0.selectedText() }
    }

    // MARK: Input encoding

    public func encodeKey(_ event: KeyEvent) -> [UInt8]? {
        withCore { $0.encodeKey(event) }
    }

    public func encodeMouse(_ event: MouseEvent) -> [UInt8]? {
        withCore { $0.encodeMouse(event) }
    }

    public func encodePaste(_ text: String) -> [UInt8] {
        let bracketed = withCore { $0.mode(2004) }
        return Self.encodePaste(text, bracketed: bracketed)
    }

    public func encodeFocus(_ focused: Bool) -> [UInt8]? {
        guard withCore({ $0.mode(1004) }) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 8)
        var written = 0
        let result = ghostty_focus_encode(
            focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST, &buffer, buffer.count, &written)
        guard result == GHOSTTY_SUCCESS, written > 0 else { return nil }
        return Array(buffer[..<written])
    }

    // MARK: Paste helpers (no terminal needed)

    static func pasteIsSafe(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { utf8 in
            utf8.withMemoryRebound(to: CChar.self) { ghostty_paste_is_safe($0.baseAddress, $0.count) }
        }
    }

    static func encodePaste(_ text: String, bracketed: Bool) -> [UInt8] {
        // ghostty_paste_encode sanitizes its input in place, so it gets a copy.
        var data = Array(text.utf8)
        return data.withUnsafeMutableBufferPointer { input -> [UInt8] in
            input.withMemoryRebound(to: CChar.self) { chars -> [UInt8] in
                var needed = 0
                let probe = ghostty_paste_encode(chars.baseAddress, chars.count, bracketed, nil, 0, &needed)
                guard probe == GHOSTTY_OUT_OF_SPACE, needed > 0 else { return [] }
                var output = [UInt8](repeating: 0, count: needed)
                var written = 0
                let result = ghostty_paste_encode(
                    chars.baseAddress, chars.count, bracketed, &output, output.count, &written)
                guard result == GHOSTTY_SUCCESS else { return [] }
                output.removeLast(output.count - written)
                return output
            }
        }
    }
}

extension TerminalEngineError {
    /// `nil` for success.
    init?(_ result: GhosttyResult) {
        switch result {
        case GHOSTTY_SUCCESS: return nil
        case GHOSTTY_OUT_OF_MEMORY: self = .outOfMemory
        case GHOSTTY_INVALID_VALUE: self = .invalidValue
        default: self = .engineFailure(code: Int32(result.rawValue))
        }
    }
}

// MARK: - Core

/// Owns the libghostty-vt handles. Not thread-safe: only touched while the
/// engine's mutex is held.
final class Core {
    private(set) var terminalHandle: GhosttyTerminal?
    private var keyEncoder: GhosttyKeyEncoder?
    private var keyEvent: GhosttyKeyEvent?
    private var mouseEncoder: GhosttyMouseEncoder?
    private var mouseEvent: GhosttyMouseEvent?

    var eventHandler: (@Sendable (TerminalEvent) -> Void)?
    private var pendingEvents: [TerminalEvent] = []

    private(set) var cols: Int
    private(set) var rows: Int
    private var cellWidthPx = 0
    private var cellHeightPx = 0

    private let renderHoldTimeout: Duration
    private var renderHoldStart: ContinuousClock.Instant?

    /// Non-wheel mouse buttons currently down, for drag reporting.
    private var pressedButtons: Set<UInt32> = []
    /// The cell of the last reported mouse event, to drop motion within a cell.
    private var lastMouseCell: TerminalPosition?

    /// The local text selection (GhosttyTerminalEngine+Selection.swift).
    var selectionRefs = SelectionRefs()

    var terminal: GhosttyTerminal { terminalHandle! }

    init(
        cols: Int, rows: Int, scrollbackLimit: Int, renderHoldTimeout: Duration, clipboardWriteMaxBytes: Int
    ) throws(TerminalEngineError) {
        guard let cols16 = UInt16(exactly: cols), let rows16 = UInt16(exactly: rows), cols16 > 0, rows16 > 0
        else { throw .invalidSize }
        self.cols = cols
        self.rows = rows
        self.renderHoldTimeout = renderHoldTimeout

        // All stored properties are initialized from here on, so `deinit`
        // runs and frees whatever was created if a later step throws.
        try Self.check(ghostty_terminal_new(nil, &terminalHandle, cols16, rows16))
        try Self.check(ghostty_key_encoder_new(nil, &keyEncoder))
        try Self.check(ghostty_key_event_new(nil, &keyEvent))
        try Self.check(ghostty_mouse_encoder_new(nil, &mouseEncoder))
        try Self.check(ghostty_mouse_event_new(nil, &mouseEvent))
        guard let terminal = terminalHandle else { throw .outOfMemory }

        // Scrollback. The byte limit defaults to a single page, so it is
        // lifted and the line limit does the bounding.
        if scrollbackLimit > 0 {
            var lines = scrollbackLimit
            var unlimitedBytes = Int(bitPattern: UInt.max)  // SIZE_MAX
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &unlimitedBytes))
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines))
        } else {
            var none = 0
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &none))
        }

        // Bound what one clipboard write may make the terminal allocate.
        var clipboardBytes = max(0, clipboardWriteMaxBytes)
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_MAX_BYTES, &clipboardBytes))

        // Grapheme clustering on, now and after a terminal reset.
        var clustering = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2027, false), value: true)
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clustering))

        try installCallbacks(on: terminal)
    }

    deinit {
        // Every free function accepts NULL.
        selectionRefs.free()
        ghostty_mouse_event_free(mouseEvent)
        ghostty_mouse_encoder_free(mouseEncoder)
        ghostty_key_event_free(keyEvent)
        ghostty_key_encoder_free(keyEncoder)
        ghostty_terminal_free(terminalHandle)
    }

    private static func check(_ result: GhosttyResult) throws(TerminalEngineError) {
        if let error = TerminalEngineError(result) { throw error }
    }

    // MARK: Callbacks

    private static func core(_ userdata: UnsafeMutableRawPointer?) -> Core? {
        guard let userdata else { return nil }
        return Unmanaged<Core>.fromOpaque(userdata).takeUnretainedValue()
    }

    /// Registers the effect callbacks. Deliberately absent:
    /// `GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ`. With no read callback the
    /// library ignores OSC 52 read requests, which is the security rule in
    /// CLAUDE.md. Do not add one.
    private func installCallbacks(on terminal: GhosttyTerminal) throws(TerminalEngineError) {
        // Unretained: the terminal never outlives `self` (freed in deinit) and
        // callbacks only run inside calls made by `self`.
        let userdata = Unmanaged.passUnretained(self).toOpaque()
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, userdata))

        let writePty: GhosttyTerminalWritePtyFn = { _, userdata, data, length in
            guard let core = Core.core(userdata), let data, length > 0 else { return }
            core.appendPtyWrite(UnsafeBufferPointer(start: data, count: length))
        }
        try set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(writePty, to: UnsafeRawPointer.self))

        let bell: GhosttyTerminalBellFn = { _, userdata in
            Core.core(userdata)?.pendingEvents.append(.bell)
        }
        try set(terminal, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bell, to: UnsafeRawPointer.self))

        let titleChanged: GhosttyTerminalTitleChangedFn = { _, userdata in
            guard let core = Core.core(userdata) else { return }
            core.pendingEvents.append(.titleChanged(core.title()))
        }
        try set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(titleChanged, to: UnsafeRawPointer.self))

        let renderHold: GhosttyTerminalRenderHoldFn = { _, userdata, held in
            Core.core(userdata)?.renderHoldStart = held ? ContinuousClock.now : nil
        }
        try set(terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, unsafeBitCast(renderHold, to: UnsafeRawPointer.self))

        let size: GhosttyTerminalSizeFn = { _, userdata, out in
            guard let core = Core.core(userdata), let out else { return false }
            out.pointee = GhosttySizeReportSize(
                rows: UInt16(clamping: core.rows), columns: UInt16(clamping: core.cols),
                cell_width: UInt32(clamping: core.cellWidthPx), cell_height: UInt32(clamping: core.cellHeightPx))
            return true
        }
        try set(terminal, GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(size, to: UnsafeRawPointer.self))

        let clipboardWrite: GhosttyTerminalClipboardWriteFn = { _, userdata, write in
            guard let core = Core.core(userdata), let write else { return }
            core.handleClipboardWrite(write)
        }
        try set(
            terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, unsafeBitCast(clipboardWrite, to: UnsafeRawPointer.self))
    }

    private func set(
        _ terminal: GhosttyTerminal, _ option: GhosttyTerminalOption, _ value: UnsafeRawPointer?
    ) throws(TerminalEngineError) {
        try Self.check(ghostty_terminal_set(terminal, option, value))
    }

    private func appendPtyWrite(_ bytes: UnsafeBufferPointer<UInt8>) {
        // Replies produced back to back are one write.
        if case .ptyWrite(var existing)? = pendingEvents.last {
            existing.append(contentsOf: bytes)
            pendingEvents[pendingEvents.count - 1] = .ptyWrite(existing)
        } else {
            pendingEvents.append(.ptyWrite(Array(bytes)))
        }
    }

    private func handleClipboardWrite(_ write: UnsafePointer<GhosttyClipboardWrite>) {
        let request = write.pointee
        let target: TerminalClipboardWrite.Target =
            switch request.location {
            case GHOSTTY_CLIPBOARD_LOCATION_SELECTION: .selection
            case GHOSTTY_CLIPBOARD_LOCATION_PRIMARY: .primary
            default: .clipboard
            }

        var outcome = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
        if request.contents_len == 0 {
            pendingEvents.append(.clipboardWrite(TerminalClipboardWrite(target: target, payload: nil)))
        } else if let text = Self.textRepresentation(
            UnsafeBufferPointer(start: request.contents, count: request.contents_len))
        {
            pendingEvents.append(.clipboardWrite(TerminalClipboardWrite(target: target, payload: text)))
        } else {
            // Only text reaches the host; images and other types are refused.
            outcome = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED
        }

        // OSC 52 has no acknowledgement and discards this. It only matters to
        // Kitty clipboard (OSC 5522) writes, which expect a status.
        var reply = GhosttyClipboardWriteReply()
        ghostty_sized_init(&reply, MemoryLayout<GhosttyClipboardWriteReply>.size)
        reply.result = outcome
        reply.remember = false
        request.reply?(write, &reply)
    }

    private static func textRepresentation(_ contents: UnsafeBufferPointer<GhosttyClipboardContent>) -> [UInt8]? {
        func bytes(_ string: GhosttyString) -> UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(start: string.ptr, count: string.ptr == nil ? 0 : string.len)
        }
        let plain = Array("text/plain".utf8)
        // Prefer exactly text/plain (with or without parameters), then any text/*.
        let preferred = contents.first { bytes($0.mime).starts(with: plain) }
        let fallback = contents.first { bytes($0.mime).starts(with: Array("text/".utf8)) }
        guard let content = preferred ?? fallback else { return nil }
        return Array(bytes(content.data))
    }

    func takeEvents() -> [TerminalEvent] {
        guard !pendingEvents.isEmpty else { return [] }
        defer { pendingEvents = [] }
        return pendingEvents
    }

    // MARK: Geometry

    func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) -> TerminalEngineError? {
        guard let cols16 = UInt16(exactly: cols), let rows16 = UInt16(exactly: rows), cols16 > 0, rows16 > 0,
            let width = UInt32(exactly: cellWidthPx), let height = UInt32(exactly: cellHeightPx)
        else { return .invalidSize }
        // A selection does not survive a new grid (reflow moves its text; ADR 0016).
        if cols != self.cols || rows != self.rows { clearSelection() }
        let result = ghostty_terminal_resize(terminal, cols16, rows16, width, height)
        if let error = TerminalEngineError(result) {
            return error == .invalidValue ? .invalidSize : error
        }
        self.cols = cols
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
        return nil
    }

    func isRenderHeld(now: ContinuousClock.Instant) -> Bool {
        guard let start = renderHoldStart else { return false }
        return now - start < renderHoldTimeout
    }

    func setColor(_ option: GhosttyTerminalOption, _ color: TerminalColor?) {
        if let color {
            var rgb = GhosttyColorRgb(r: color.r, g: color.g, b: color.b)
            _ = ghostty_terminal_set(terminal, option, &rgb)
        } else {
            _ = ghostty_terminal_set(terminal, option, nil)
        }
    }

    // MARK: State queries

    func mode(_ value: UInt16, ansi: Bool = false) -> Bool {
        var config = GhosttyTerminalModeConfig(mode: ghostty_mode_new(value, ansi), value: false)
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS else {
            return false
        }
        return config.value
    }

    func modes() -> TerminalModes {
        var modes = TerminalModes()
        modes.synchronizedOutput = mode(2026)
        modes.bracketedPaste = mode(2004)
        modes.applicationCursorKeys = mode(1)
        modes.focusEvents = mode(1004)

        // The C API exposes the tracking mode and format only as individual
        // DEC modes; the widest enabled one wins, as in xterm.
        modes.mouseTracking =
            if mode(1003) { .any } else if mode(1002) { .button } else if mode(1000) { .normal } else if mode(9) {
                .x10
            } else { .none }
        modes.mouseFormat =
            if mode(1016) { .sgrPixels } else if mode(1006) { .sgr } else if mode(1015) { .urxvt } else if mode(1005)
            { .utf8 } else { .x10 }

        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        _ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        modes.alternateScreen = screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE

        var kitty: UInt8 = 0
        _ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kitty)
        modes.kittyKeyboardFlags = TerminalModes.KittyKeyboardFlags(rawValue: kitty)
        return modes
    }

    func title() -> String {
        var string = GhosttyString()
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_TITLE, &string) == GHOSTTY_SUCCESS,
            let pointer = string.ptr, string.len > 0
        else { return "" }
        // Borrowed until the next mutating call; copied here.
        return String(decoding: UnsafeBufferPointer(start: pointer, count: string.len), as: UTF8.self)
    }

    func viewportRef(column: Int, row: Int) -> GhosttyGridRef? {
        guard column >= 0, column < cols, row >= 0, row < rows else { return nil }
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_VIEWPORT
        point.value.coordinate = GhosttyPointCoordinate(x: UInt16(column), y: UInt32(row))
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS else { return nil }
        return ref
    }

    func hyperlinkURI(column: Int, row: Int) -> String? {
        guard var ref = viewportRef(column: column, row: row) else { return nil }
        var length = 0
        guard ghostty_grid_ref_hyperlink_uri(&ref, nil, 0, &length) == GHOSTTY_OUT_OF_SPACE, length > 0 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: length)
        var written = 0
        guard ghostty_grid_ref_hyperlink_uri(&ref, &buffer, buffer.count, &written) == GHOSTTY_SUCCESS, written > 0
        else { return nil }
        return String(decoding: buffer[..<written], as: UTF8.self)
    }

    func text(inViewportRows range: Range<Int>) -> [TerminalTextRow] {
        let range = range.clamped(to: 0..<rows)
        var result: [TerminalTextRow] = []
        result.reserveCapacity(range.count)
        var codepoints = [UInt32](repeating: 0, count: 16)

        for y in range {
            var text = ""
            var columns: [Int] = []
            var pendingBlanks: [Int] = []
            var wraps = false

            for x in 0..<cols {
                guard var ref = viewportRef(column: x, row: y) else { continue }
                if x == 0 {
                    var row: GhosttyRow = 0
                    if ghostty_grid_ref_row(&ref, &row) == GHOSTTY_SUCCESS {
                        _ = ghostty_row_get(row, GHOSTTY_ROW_DATA_WRAP, &wraps)
                    }
                }

                var count = 0
                var status = ghostty_grid_ref_graphemes(&ref, &codepoints, codepoints.count, &count)
                if status == GHOSTTY_OUT_OF_SPACE {
                    codepoints = [UInt32](repeating: 0, count: count)
                    status = ghostty_grid_ref_graphemes(&ref, &codepoints, codepoints.count, &count)
                }
                guard status == GHOSTTY_SUCCESS else { continue }

                if count == 0 {
                    // Spacers belong to a wide character; only real blanks
                    // become spaces.
                    var cell: GhosttyCell = 0
                    var wide = GHOSTTY_CELL_WIDE_NARROW
                    if ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS {
                        _ = ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide)
                    }
                    if wide == GHOSTTY_CELL_WIDE_NARROW { pendingBlanks.append(x) }
                    continue
                }

                for blank in pendingBlanks {
                    text.append(" ")
                    columns.append(blank)
                }
                pendingBlanks.removeAll(keepingCapacity: true)

                var cluster = String.UnicodeScalarView()
                for value in codepoints[..<count] {
                    cluster.append(Unicode.Scalar(value) ?? "\u{FFFD}")
                }
                let string = String(cluster)
                text.append(string)
                // Normally one Character per cell; if Swift segments the
                // cluster differently, every piece maps to this column.
                columns.append(contentsOf: repeatElement(x, count: string.count))
            }
            result.append(TerminalTextRow(row: y, text: text, columns: columns, wrapsToNextRow: wraps))
        }
        return result
    }

    // MARK: Key encoding

    private struct ResolvedKey {
        var key: GhosttyKey
        var text = ""
        var unshiftedCodepoint: UInt32 = 0
        var modifiers: KeyModifiers
        var consumed: KeyModifiers = []
    }

    /// US-layout pairs: the character a key types alone and with Shift.
    private static let unshiftedPunctuation = Array("`1234567890-=[]\\;',./".utf8)
    private static let shiftedPunctuation = Array("~!@#$%^&*()_+{}|:\"<>?".utf8)
    private static let punctuationKeys: [GhosttyKey] = [
        GHOSTTY_KEY_BACKQUOTE, GHOSTTY_KEY_DIGIT_1, GHOSTTY_KEY_DIGIT_2, GHOSTTY_KEY_DIGIT_3, GHOSTTY_KEY_DIGIT_4,
        GHOSTTY_KEY_DIGIT_5, GHOSTTY_KEY_DIGIT_6, GHOSTTY_KEY_DIGIT_7, GHOSTTY_KEY_DIGIT_8, GHOSTTY_KEY_DIGIT_9,
        GHOSTTY_KEY_DIGIT_0, GHOSTTY_KEY_MINUS, GHOSTTY_KEY_EQUAL, GHOSTTY_KEY_BRACKET_LEFT,
        GHOSTTY_KEY_BRACKET_RIGHT, GHOSTTY_KEY_BACKSLASH, GHOSTTY_KEY_SEMICOLON, GHOSTTY_KEY_QUOTE,
        GHOSTTY_KEY_COMMA, GHOSTTY_KEY_PERIOD, GHOSTTY_KEY_SLASH,
    ]

    private static func resolve(_ event: KeyEvent) -> ResolvedKey {
        let modifiers = event.modifiers
        func special(_ key: GhosttyKey) -> ResolvedKey { ResolvedKey(key: key, modifiers: modifiers) }

        switch event.key {
        case .enter: return special(GHOSTTY_KEY_ENTER)
        case .tab: return special(GHOSTTY_KEY_TAB)
        case .escape: return special(GHOSTTY_KEY_ESCAPE)
        case .backspace: return special(GHOSTTY_KEY_BACKSPACE)
        case .delete: return special(GHOSTTY_KEY_DELETE)
        case .insert: return special(GHOSTTY_KEY_INSERT)
        case .home: return special(GHOSTTY_KEY_HOME)
        case .end: return special(GHOSTTY_KEY_END)
        case .pageUp: return special(GHOSTTY_KEY_PAGE_UP)
        case .pageDown: return special(GHOSTTY_KEY_PAGE_DOWN)
        case .arrowUp: return special(GHOSTTY_KEY_ARROW_UP)
        case .arrowDown: return special(GHOSTTY_KEY_ARROW_DOWN)
        case .arrowLeft: return special(GHOSTTY_KEY_ARROW_LEFT)
        case .arrowRight: return special(GHOSTTY_KEY_ARROW_RIGHT)
        case .function(let number):
            guard (1...25).contains(number) else { return special(GHOSTTY_KEY_UNIDENTIFIED) }
            return special(GhosttyKey(rawValue: GHOSTTY_KEY_F1.rawValue + UInt32(number - 1)))
        case .character(let character):
            return resolve(character, modifiers: modifiers)
        }
    }

    private static func resolve(_ character: Character, modifiers: KeyModifiers) -> ResolvedKey {
        let scalars = character.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first, scalar.isASCII else {
            // Not a key we can name: the encoder sends the text.
            var resolved = ResolvedKey(key: GHOSTTY_KEY_UNIDENTIFIED, text: String(character), modifiers: modifiers)
            if scalars.count == 1, let scalar = scalars.first { resolved.unshiftedCodepoint = scalar.value }
            return resolved
        }
        let byte = UInt8(scalar.value)

        // Control characters are keys, not text.
        switch byte {
        case 0x0D, 0x0A: return ResolvedKey(key: GHOSTTY_KEY_ENTER, modifiers: modifiers)
        case 0x09: return ResolvedKey(key: GHOSTTY_KEY_TAB, modifiers: modifiers)
        case 0x1B: return ResolvedKey(key: GHOSTTY_KEY_ESCAPE, modifiers: modifiers)
        case 0x08, 0x7F: return ResolvedKey(key: GHOSTTY_KEY_BACKSPACE, modifiers: modifiers)
        case 0x01...0x1A:
            // ^A ... ^Z typed as a raw control character.
            return resolve(
                Character(Unicode.Scalar(byte + 0x60)), modifiers: modifiers.union(.control))
        case 0x00...0x1F:
            return ResolvedKey(key: GHOSTTY_KEY_UNIDENTIFIED, modifiers: modifiers)
        default: break
        }

        var key = GHOSTTY_KEY_UNIDENTIFIED
        var unshifted = byte
        var shifted: UInt8? = nil  // what the key types with Shift, when known

        switch byte {
        case UInt8(ascii: " "):
            key = GHOSTTY_KEY_SPACE
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            key = GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + UInt32(byte - UInt8(ascii: "a")))
            shifted = byte - 0x20
        case UInt8(ascii: "A")...UInt8(ascii: "Z"):
            unshifted = byte + 0x20
            key = GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + UInt32(unshifted - UInt8(ascii: "a")))
            shifted = byte
        default:
            if let index = unshiftedPunctuation.firstIndex(of: byte) {
                key = punctuationKeys[index]
                shifted = shiftedPunctuation[index]
            } else if let index = shiftedPunctuation.firstIndex(of: byte) {
                key = punctuationKeys[index]
                unshifted = unshiftedPunctuation[index]
                shifted = byte
            }
        }

        var resolved = ResolvedKey(key: key, modifiers: modifiers)
        resolved.unshiftedCodepoint = UInt32(unshifted)
        var produced = byte
        if byte != unshifted {
            // Given the shifted character: Shift was held to type it.
            resolved.modifiers.insert(.shift)
        } else if modifiers.contains(.shift), let shifted {
            produced = shifted
        }
        if produced != unshifted { resolved.consumed.insert(.shift) }
        resolved.text = String(Unicode.Scalar(produced))
        return resolved
    }

    private static func ghosttyMods(_ modifiers: KeyModifiers) -> GhosttyMods {
        var mods: Int32 = 0
        if modifiers.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT }
        if modifiers.contains(.control) { mods |= GHOSTTY_MODS_CTRL }
        if modifiers.contains(.alt) { mods |= GHOSTTY_MODS_ALT }
        if modifiers.contains(.super) { mods |= GHOSTTY_MODS_SUPER }
        return GhosttyMods(mods)
    }

    /// Ctrl-[, Ctrl-I and Ctrl-M are Escape, Tab and Enter on every classic
    /// terminal, and people type them that way (Ctrl-[ to leave insert mode in
    /// vi). libghostty's legacy encoder instead follows the "fixterms"
    /// proposal and sends CSI u sequences (`ESC [ 91 ; 5 u`) for exactly these
    /// three, which programs that did not opt into an extended keyboard
    /// protocol do not understand. So while the Kitty keyboard protocol is
    /// off, they are encoded as the keys they alias. Once a program enables
    /// the protocol it gets the unambiguous encoding.
    private func applyLegacyControlAliases(_ resolved: inout ResolvedKey) {
        guard resolved.modifiers.subtracting(.alt) == .control else { return }
        let alias: GhosttyKey
        switch resolved.unshiftedCodepoint {
        case UInt32(UInt8(ascii: "[")): alias = GHOSTTY_KEY_ESCAPE
        case UInt32(UInt8(ascii: "i")): alias = GHOSTTY_KEY_TAB
        case UInt32(UInt8(ascii: "m")): alias = GHOSTTY_KEY_ENTER
        default: return
        }
        var kittyFlags: UInt8 = 0
        _ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kittyFlags)
        guard kittyFlags == 0 else { return }
        resolved = ResolvedKey(key: alias, modifiers: resolved.modifiers.subtracting(.control))
    }

    func encodeKey(_ event: KeyEvent) -> [UInt8]? {
        guard let keyEncoder, let keyEvent else { return nil }
        var resolved = Self.resolve(event)
        applyLegacyControlAliases(&resolved)

        _ = ghostty_key_encoder_set_from_terminal(keyEncoder, terminal)
        // set_from_terminal resets this. Alt must always mean Alt (ESC
        // prefix), also on Apple platforms where it is the Option key.
        var optionAsAlt = GHOSTTY_OPTION_AS_ALT_TRUE
        _ = ghostty_key_encoder_set(keyEncoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &optionAsAlt)

        _ = ghostty_key_event_set_action(keyEvent, GHOSTTY_KEY_ACTION_PRESS)
        _ = ghostty_key_event_set_key(keyEvent, resolved.key)
        _ = ghostty_key_event_set_mods(keyEvent, Self.ghosttyMods(resolved.modifiers))
        _ = ghostty_key_event_set_consumed_mods(keyEvent, Self.ghosttyMods(resolved.consumed))
        _ = ghostty_key_event_set_composing(keyEvent, false)
        _ = ghostty_key_event_set_unshifted_codepoint(keyEvent, resolved.unshiftedCodepoint)

        // The event borrows the text, so it is set and cleared inside the
        // scope that keeps the bytes alive.
        return resolved.text.withUTF8 { utf8 -> [UInt8]? in
            _ = ghostty_key_event_set_utf8(keyEvent, GhosttyString(ptr: utf8.baseAddress, len: utf8.count))
            defer { _ = ghostty_key_event_set_utf8(keyEvent, GhosttyString(ptr: nil, len: 0)) }

            var buffer = [UInt8](repeating: 0, count: 128)
            var written = 0
            var result = ghostty_key_encoder_encode(keyEncoder, keyEvent, &buffer, buffer.count, &written)
            if result == GHOSTTY_OUT_OF_SPACE {
                buffer = [UInt8](repeating: 0, count: written)
                result = ghostty_key_encoder_encode(keyEncoder, keyEvent, &buffer, buffer.count, &written)
            }
            guard result == GHOSTTY_SUCCESS, written > 0 else { return nil }
            return Array(buffer[..<written])
        }
    }

    // MARK: Mouse encoding

    func encodeMouse(_ event: MouseEvent) -> [UInt8]? {
        guard let mouseEncoder, let mouseEvent else { return nil }
        // Takes the tracking mode and format from the terminal. It also
        // clears the encoder's own last-cell memory (as does setting the size
        // below), so motion deduplication is done here instead.
        _ = ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal)

        // Without a known cell size, one pixel per cell keeps cell
        // coordinates correct.
        let cellWidth = max(1, cellWidthPx)
        let cellHeight = max(1, cellHeightPx)
        var size = GhosttyMouseEncoderSize()
        ghostty_sized_init(&size, MemoryLayout<GhosttyMouseEncoderSize>.size)
        size.screen_width = UInt32(clamping: cols * cellWidth)
        size.screen_height = UInt32(clamping: rows * cellHeight)
        size.cell_width = UInt32(clamping: cellWidth)
        size.cell_height = UInt32(clamping: cellHeight)
        _ = ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)

        let button: GhosttyMouseButton? =
            switch event.button {
            case .left: GHOSTTY_MOUSE_BUTTON_LEFT
            case .middle: GHOSTTY_MOUSE_BUTTON_MIDDLE
            case .right: GHOSTTY_MOUSE_BUTTON_RIGHT
            case .wheelUp: GHOSTTY_MOUSE_BUTTON_FOUR
            case .wheelDown: GHOSTTY_MOUSE_BUTTON_FIVE
            case .wheelLeft: GHOSTTY_MOUSE_BUTTON_SIX
            case .wheelRight: GHOSTTY_MOUSE_BUTTON_SEVEN
            case nil: nil
            }
        let isWheel =
            switch event.button {
            case .wheelUp, .wheelDown, .wheelLeft, .wheelRight: true
            default: false
            }

        if let button, !isWheel, event.action == .press { pressedButtons.insert(button.rawValue) }
        var anyPressed = !pressedButtons.isEmpty
        _ = ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &anyPressed)
        if let button, event.action == .release { pressedButtons.remove(button.rawValue) }

        let action =
            switch event.action {
            case .press: GHOSTTY_MOUSE_ACTION_PRESS
            case .release: GHOSTTY_MOUSE_ACTION_RELEASE
            case .motion: GHOSTTY_MOUSE_ACTION_MOTION
            }
        _ = ghostty_mouse_event_set_action(mouseEvent, action)
        if let button {
            _ = ghostty_mouse_event_set_button(mouseEvent, button)
        } else {
            _ = ghostty_mouse_event_clear_button(mouseEvent)
        }
        _ = ghostty_mouse_event_set_mods(mouseEvent, Self.ghosttyMods(event.modifiers))

        let position: GhosttyMousePosition
        let cell: TerminalPosition
        switch event.position {
        case .cell(let column, let row):
            position = GhosttyMousePosition(
                x: (Float(column) + 0.5) * Float(cellWidth), y: (Float(row) + 0.5) * Float(cellHeight))
            cell = TerminalPosition(column: column, row: row)
        case .pixel(let x, let y):
            position = GhosttyMousePosition(x: x, y: y)
            cell = TerminalPosition(
                column: Int((x / Float(cellWidth)).rounded(.down)), row: Int((y / Float(cellHeight)).rounded(.down)))
        }
        _ = ghostty_mouse_event_set_position(mouseEvent, position)

        // Motion is reported once per cell, except in pixel mode (1016).
        if event.action == .motion, cell == lastMouseCell, !mode(1016) { return nil }

        var buffer = [UInt8](repeating: 0, count: 128)
        var written = 0
        var result = ghostty_mouse_encoder_encode(mouseEncoder, mouseEvent, &buffer, buffer.count, &written)
        if result == GHOSTTY_OUT_OF_SPACE {
            buffer = [UInt8](repeating: 0, count: written)
            result = ghostty_mouse_encoder_encode(mouseEncoder, mouseEvent, &buffer, buffer.count, &written)
        }
        guard result == GHOSTTY_SUCCESS, written > 0 else { return nil }
        lastMouseCell = cell
        return Array(buffer[..<written])
    }
}
