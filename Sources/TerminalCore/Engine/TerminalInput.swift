/// Modifier keys held during a key or mouse event.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    /// Alt / Option. Always treated as Alt (ESC prefix), never as a way to
    /// type special characters.
    public static let alt = KeyModifiers(rawValue: 1 << 2)
    /// Super / Command.
    public static let `super` = KeyModifiers(rawValue: 1 << 3)
}

/// A key press to encode with `TerminalEngine.encodeKey(_:)`.
public struct KeyEvent: Hashable, Sendable {
    public enum Key: Hashable, Sendable {
        /// A key that types a character, given as the character the key
        /// produces *without* Control or Alt applied: `"c"` for Ctrl-C, `"["`
        /// for Ctrl-[, `"x"` for Alt-x. Shift may be given either way: `"A"`,
        /// or `"a"` with `.shift`.
        ///
        /// Characters outside ASCII (and multi-scalar clusters such as emoji)
        /// are sent as their UTF-8 text.
        ///
        /// Two encodings to know about:
        /// - Ctrl-[, Ctrl-I and Ctrl-M send ESC, TAB and CR, as on every
        ///   classic terminal, unless the program enabled the Kitty keyboard
        ///   protocol.
        /// - Ctrl with Shift and a letter (`"C"` with `.control`) is *not*
        ///   Ctrl-C: libghostty sends `ESC [ 99 ; 6 u` so programs can tell
        ///   the two apart. Pass the lowercase letter for the control
        ///   character.
        case character(Character)
        case enter
        case tab
        case escape
        case backspace
        /// Forward delete.
        case delete
        case insert
        case home
        case end
        case pageUp
        case pageDown
        case arrowUp
        case arrowDown
        case arrowLeft
        case arrowRight
        /// F1 through F25.
        case function(Int)
    }

    public var key: Key
    public var modifiers: KeyModifiers

    public init(_ key: Key, modifiers: KeyModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// A character key, for example `KeyEvent("c", modifiers: .control)`.
    public init(_ character: Character, modifiers: KeyModifiers = []) {
        self.init(.character(character), modifiers: modifiers)
    }
}

/// A mouse event to encode with `TerminalEngine.encodeMouse(_:)`.
public struct MouseEvent: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case press
        case release
        /// Movement. `button` is the button held during a drag, or `nil`.
        case motion
    }

    public enum Button: Equatable, Sendable {
        case left
        case middle
        case right
        /// One wheel step. Send with `.press`; wheels have no release.
        case wheelUp
        case wheelDown
        case wheelLeft
        case wheelRight
    }

    public enum Position: Equatable, Sendable {
        /// A grid cell of the viewport, 0-based.
        case cell(column: Int, row: Int)
        /// Pixels from the top-left corner of the grid, in the unit of the
        /// cell size given to `TerminalEngine.resize`.
        case pixel(x: Float, y: Float)
    }

    public var action: Action
    public var button: Button?
    public var position: Position
    public var modifiers: KeyModifiers

    public init(action: Action, button: Button?, position: Position, modifiers: KeyModifiers = []) {
        self.action = action
        self.button = button
        self.position = position
        self.modifiers = modifiers
    }

    /// One wheel step at a cell.
    public static func wheel(
        _ direction: Button, column: Int, row: Int, modifiers: KeyModifiers = []
    ) -> MouseEvent {
        MouseEvent(action: .press, button: direction, position: .cell(column: column, row: row), modifiers: modifiers)
    }
}
