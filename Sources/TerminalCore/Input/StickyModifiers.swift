/// The state of one sticky modifier, for key bar highlighting.
public enum StickyModifierPhase: Hashable, Sendable {
    case off
    /// One-shot: applies to the next key or typed character, then turns off.
    case armed
    /// Applies to every key and typed character until tapped again.
    case locked
}

/// The phase of every sticky modifier.
public struct StickyModifierState: Hashable, Sendable {
    public var ctrl: StickyModifierPhase
    public var alt: StickyModifierPhase
    public var shift: StickyModifierPhase

    public init(ctrl: StickyModifierPhase = .off, alt: StickyModifierPhase = .off, shift: StickyModifierPhase = .off) {
        self.ctrl = ctrl
        self.alt = alt
        self.shift = shift
    }

    public static let allOff = StickyModifierState()

    public subscript(_ key: StickyModifierKey) -> StickyModifierPhase {
        get {
            switch key {
            case .ctrl: ctrl
            case .alt: alt
            case .shift: shift
            }
        }
        set {
            switch key {
            case .ctrl: ctrl = newValue
            case .alt: alt = newValue
            case .shift: shift = newValue
            }
        }
    }

    /// The modifiers that apply to the next key: armed and locked ones.
    public var activeModifiers: KeyModifiers {
        var result: KeyModifiers = []
        for key in StickyModifierKey.allCases where self[key] != .off { result.insert(key.keyModifier) }
        return result
    }

    /// The state after a key used the active modifiers: armed ones turn off,
    /// locked ones stay.
    public var consumingOneShots: StickyModifierState {
        var result = self
        for key in StickyModifierKey.allCases where self[key] == .armed { result[key] = .off }
        return result
    }
}

/// Tap handling for sticky modifiers.
///
/// Rules (per modifier, independent of the others):
/// - off, tap → armed (one-shot)
/// - armed, tap within `doubleTapInterval` of the tap that armed it → locked
/// - armed, tap later than that → off (cancels the one-shot)
/// - locked, tap → off
struct StickyModifierMachine: Sendable {
    var state = StickyModifierState.allOff
    var doubleTapInterval: Double
    private var armedAt: [StickyModifierKey: Double] = [:]

    init(doubleTapInterval: Double = InputController.defaultModifierDoubleTapInterval) {
        self.doubleTapInterval = doubleTapInterval
    }

    mutating func tap(_ key: StickyModifierKey, at time: Double) {
        switch state[key] {
        case .off:
            state[key] = .armed
            armedAt[key] = time
        case .armed:
            let armed = armedAt[key] ?? -.infinity
            let delta = time - armed
            state[key] = (delta >= 0 && delta <= doubleTapInterval) ? .locked : .off
            armedAt[key] = nil
        case .locked:
            state[key] = .off
        }
    }

    mutating func consumeOneShots() {
        state = state.consumingOneShots
        for key in StickyModifierKey.allCases where state[key] == .off { armedAt[key] = nil }
    }

    mutating func clear(_ key: StickyModifierKey) {
        state[key] = .off
        armedAt[key] = nil
    }

    mutating func reset() {
        state = .allOff
        armedAt = [:]
    }
}
