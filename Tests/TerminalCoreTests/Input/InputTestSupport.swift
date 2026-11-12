import Synchronization
import TerminalCore

/// A fake encoder with predictable output, recording every call.
final class FakeEncoder: TerminalInputEncoder {
    struct State {
        var keys: [KeyEvent] = []
        var mice: [MouseEvent] = []
        var pastes: [String] = []
        var mouseEnabled = true
    }

    let state = Mutex(State())

    var keys: [KeyEvent] { state.withLock { $0.keys } }
    var mice: [MouseEvent] { state.withLock { $0.mice } }
    var pastes: [String] { state.withLock { $0.pastes } }
    var mouseEnabled: Bool {
        get { state.withLock { $0.mouseEnabled } }
        set { state.withLock { $0.mouseEnabled = newValue } }
    }

    /// `<key description>` per key, so tests can read what was asked for.
    func encodeKey(_ event: KeyEvent) -> [UInt8]? {
        state.withLock { $0.keys.append(event) }
        return Array("<\(Self.describe(event))>".utf8)
    }

    func encodeMouse(_ event: MouseEvent) -> [UInt8]? {
        state.withLock { state -> [UInt8]? in
            state.mice.append(event)
            guard state.mouseEnabled else { return nil }
            return Array("{\(event.button.map { "\($0)" } ?? "none")}".utf8)
        }
    }

    func encodePaste(_ text: String) -> [UInt8] {
        state.withLock { $0.pastes.append(text) }
        return Array("[paste:\(text)]".utf8)
    }

    static func describe(_ event: KeyEvent) -> String {
        var parts: [String] = []
        if event.modifiers.contains(.control) { parts.append("C") }
        if event.modifiers.contains(.alt) { parts.append("A") }
        if event.modifiers.contains(.shift) { parts.append("S") }
        switch event.key {
        case .character(let c): parts.append(String(c))
        default: parts.append("\(event.key)")
        }
        return parts.joined(separator: "-")
    }
}

/// All bytes sent by a list of effects, as readable text (`^[` for ESC).
func sent(_ effects: [InputEffect]) -> String {
    var bytes: [UInt8] = []
    for case .send(let chunk) in effects { bytes += chunk }
    return visible(bytes) ?? ""
}

/// The effects with sends shown readably, for whole-list comparisons.
enum Shown: Equatable, CustomStringConvertible {
    case send(String)
    case other(InputEffect)

    var description: String {
        switch self {
        case .send(let s): "send(\(s))"
        case .other(let e): "\(e)"
        }
    }
}

func shown(_ effects: [InputEffect]) -> [Shown] {
    effects.map { effect in
        if case .send(let bytes) = effect { return .send(visible(bytes) ?? "") }
        return .other(effect)
    }
}
