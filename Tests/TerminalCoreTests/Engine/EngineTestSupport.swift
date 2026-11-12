import Synchronization
import TerminalCore
import Testing

/// Collects the events an engine emits.
final class EventRecorder: Sendable {
    private let storage = Mutex<[TerminalEvent]>([])

    var events: [TerminalEvent] { storage.withLock { $0 } }

    func record(_ event: TerminalEvent) {
        storage.withLock { $0.append(event) }
    }

    func clear() {
        storage.withLock { $0.removeAll() }
    }

    /// Everything written back to the pty, concatenated, as text.
    var ptyText: String {
        var bytes: [UInt8] = []
        for case .ptyWrite(let chunk) in events { bytes += chunk }
        return String(decoding: bytes, as: UTF8.self)
    }
}

let esc = "\u{1b}"

func makeEngine(
    cols: Int = 80, rows: Int = 24, scrollbackLimit: Int = 1000, renderHoldTimeout: Duration = .seconds(60)
) throws -> (engine: GhosttyTerminalEngine, events: EventRecorder) {
    let engine = try GhosttyTerminalEngine(
        cols: cols, rows: rows, scrollbackLimit: scrollbackLimit, renderHoldTimeout: renderHoldTimeout)
    let recorder = EventRecorder()
    engine.setEventHandler { recorder.record($0) }
    return (engine, recorder)
}

/// A fresh, fully updated snapshot of the engine's viewport.
func snapshot(_ engine: GhosttyTerminalEngine) throws -> [TerminalRenderRow] {
    let state = try engine.makeRenderState()
    state.update(honoringRenderHold: false)
    return state.rows()
}

/// Bytes as a string with ESC shown as `^[`, for readable golden tests.
func visible(_ bytes: [UInt8]?) -> String? {
    guard let bytes else { return nil }
    var result = ""
    for byte in bytes {
        switch byte {
        case 0x1B: result += "^["
        case 0x20...0x7E: result.append(Character(Unicode.Scalar(byte)))
        default:
            let hex = String(byte, radix: 16, uppercase: true)
            result += "<" + (hex.count == 1 ? "0" : "") + hex + ">"
        }
    }
    return result
}
