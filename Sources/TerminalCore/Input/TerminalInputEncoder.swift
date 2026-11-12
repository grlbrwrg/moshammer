/// The part of a terminal engine that turns input into bytes for the current
/// terminal modes. `InputController` depends only on this, so tests can use
/// the real `GhosttyTerminalEngine` or a fake.
public protocol TerminalInputEncoder: AnyObject, Sendable {
    /// See `TerminalEngine.encodeKey(_:)`.
    func encodeKey(_ event: KeyEvent) -> [UInt8]?
    /// See `TerminalEngine.encodeMouse(_:)`. `nil` when the remote program
    /// has not enabled mouse reporting.
    func encodeMouse(_ event: MouseEvent) -> [UInt8]?
    /// See `TerminalEngine.encodePaste(_:)`.
    func encodePaste(_ text: String) -> [UInt8]
}

extension GhosttyTerminalEngine: TerminalInputEncoder {}
