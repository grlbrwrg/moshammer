import MoshammerConfig
import TerminalCore

/// Turns the config's serialisable input model into the runtime types of `TerminalCore`.
///
/// Nothing here throws or traps: whatever cannot be mapped is left out and reported as a
/// `ConfigIssue` with the path of the offending setting, so a hand-edited file that slipped past
/// validation costs one button, never the session.
public enum ActionMapping {
    /// How deep `{ zellij = … }` references may nest before we give up (validation forbids
    /// nesting altogether; this only guards against a cycle in a hand-built model).
    static let maxZellijDepth = 4

    /// The runtime action for `action`, with `{ zellij = "name" }` references resolved through
    /// `zellijActions`. `nil` (plus an issue) when the action cannot be performed.
    public static func terminalAction(
        for action: Action, zellijActions: [String: Action] = [:], path: String, issues: inout [ConfigIssue]
    ) -> TerminalAction? {
        map(action, zellijActions, path: path, depth: 0, issues: &issues)
    }

    private static func map(
        _ action: Action, _ zellij: [String: Action], path: String, depth: Int, issues: inout [ConfigIssue]
    ) -> TerminalAction? {
        switch action.kind {
        case .key(let chord):
            var modifiers: KeyModifiers = []
            if chord.ctrl { modifiers.insert(.control) }
            if chord.alt { modifiers.insert(.alt) }
            if chord.shift { modifiers.insert(.shift) }
            guard let event = KeyEvent(named: chord.key, modifiers: modifiers) else {
                issues.append(ConfigIssue(.error, path: path, unknownKeyMessage(chord.key)))
                return nil
            }
            return .key(event)

        case .text(let text, let enter):
            guard !text.isEmpty || enter else {
                issues.append(ConfigIssue(.error, path: path, "text is empty, so the action would send nothing"))
                return nil
            }
            return .text(text, enter: enter)

        case .sequence(let steps, let delayMs):
            var mapped: [TerminalAction] = []
            for (index, step) in steps.enumerated() {
                if let one = map(step, zellij, path: "\(path)[\(index)]", depth: depth, issues: &issues) {
                    mapped.append(one)
                }
            }
            guard !mapped.isEmpty else {
                if steps.isEmpty {
                    issues.append(ConfigIssue(.error, path: path, "sequence is empty, so the action would send nothing"))
                }
                return nil
            }
            return .sequence(mapped, delay: .milliseconds(min(max(delayMs, 0), 5000)))

        case .modifier(let modifier):
            guard let key = StickyModifierKey(rawValue: modifier.rawValue) else {
                issues.append(ConfigIssue(.error, path: path, "unknown modifier \"\(modifier.rawValue)\"; use ctrl or alt"))
                return nil
            }
            return .modifier(key)

        case .paste: return .paste
        case .voice: return .voice
        case .voiceLanguageToggle: return .voiceLanguageToggle
        case .openSessionPicker: return .openSessionPicker
        case .openMenu: return .openMenu

        case .switchSession(let target):
            switch target {
            case .next: return .switchSession(.next)
            case .previous: return .switchSession(.previous)
            case .index(let index):
                guard index >= 1 else {
                    issues.append(ConfigIssue(.error, path: path, "session numbers start at 1, found \(index)"))
                    return nil
                }
                return .switchSession(.index(index))
            }

        case .zellij(let name):
            guard let definition = zellij[name] else {
                let known = zellij.keys.sorted().joined(separator: ", ")
                issues.append(ConfigIssue(
                    .error, path: path,
                    "unknown Zellij action \"\(name)\"; define it in [zellij_actions]" + (known.isEmpty ? "" : "; available: \(known)")))
                return nil
            }
            guard depth < maxZellijDepth else {
                issues.append(ConfigIssue(.error, path: path, "Zellij action \"\(name)\" refers to itself"))
                return nil
            }
            return map(definition, zellij, path: "zellij_actions.\(name)", depth: depth + 1, issues: &issues)

        case .dpad:
            // Not an input: `KeyBarModel` turns a button with this action into an arrow pad
            // before it gets here. Anywhere else there is nothing to perform.
            issues.append(ConfigIssue(.error, path: path, dpadPlacementMessage))
            return nil
        }
    }

    static let dpadPlacementMessage =
        "\"dpad\" (the arrow pad) only works as the action of a key bar button"

    static func unknownKeyMessage(_ name: String) -> String {
        "unknown key \"\(name)\"; use a single character or one of: \(KeyChord.namedKeys.joined(separator: ", "))"
    }

    // MARK: Gestures

    /// The gesture map as runtime actions. Gestures whose action cannot be mapped are left
    /// unassigned.
    public static func gestureActions(
        for map: GestureMap, zellijActions: [String: Action] = [:], path: String = "gesture_maps", issues: inout [ConfigIssue]
    ) -> [TerminalGesture: TerminalAction] {
        var result: [TerminalGesture: TerminalAction] = [:]
        for gesture in Gesture.allCases {
            guard let action = map[gesture], let runtime = TerminalGesture(rawValue: gesture.rawValue) else { continue }
            result[runtime] = terminalAction(
                for: action, zellijActions: zellijActions, path: "\(path).\(gesture.rawValue)", issues: &issues)
        }
        return result
    }

    // MARK: Scrolling

    /// The profile's scroll settings as a `ScrollConfiguration`. `keys` mode without usable
    /// `up`/`down` actions falls back to `wheel` (with an issue); non-positive numbers fall back
    /// to the defaults.
    public static func scrollConfiguration(
        for settings: ScrollSettings, zellijActions: [String: Action] = [:], path: String = "scroll",
        issues: inout [ConfigIssue]
    ) -> ScrollConfiguration {
        let defaults = ScrollConfiguration()
        var configuration = ScrollConfiguration(mode: .wheel)

        if settings.pixelsPerStep > 0, settings.pixelsPerStep.isFinite {
            configuration.pointsPerStep = settings.pixelsPerStep
        } else {
            configuration.pointsPerStep = defaults.pointsPerStep
            issues.append(ConfigIssue(.error, path: "\(path).pixels_per_step", "must be greater than 0; using \(defaults.pointsPerStep)"))
        }
        if settings.acceleration > 0, settings.acceleration.isFinite {
            configuration.acceleration = settings.acceleration
        } else {
            configuration.acceleration = defaults.acceleration
            issues.append(ConfigIssue(.error, path: "\(path).acceleration", "must be greater than 0; using \(defaults.acceleration)"))
        }

        switch settings.mode {
        case .wheel:
            configuration.mode = .wheel
        case .scrollback:
            configuration.mode = .scrollback
        case .keys:
            if let keys = keyScrollMode(for: settings, zellijActions: zellijActions, path: path, issues: &issues) {
                configuration.mode = keys
            } else {
                issues.append(ConfigIssue(.warning, path: "\(path).mode", "\"keys\" needs working up and down actions; scrolling sends wheel events instead"))
            }
        }
        return configuration
    }

    /// `.keys(up:down:)` from the settings' `up`/`down` actions, whatever the configured mode
    /// is. `nil` when either is missing or cannot be mapped.
    public static func keyScrollMode(
        for settings: ScrollSettings, zellijActions: [String: Action] = [:], path: String = "scroll",
        issues: inout [ConfigIssue]
    ) -> TerminalScrollMode? {
        func side(_ action: Action?, _ name: String) -> TerminalAction? {
            guard let action else {
                if settings.mode == .keys {
                    issues.append(ConfigIssue(.error, path: "\(path).\(name)", "is required when mode = \"keys\""))
                }
                return nil
            }
            return terminalAction(for: action, zellijActions: zellijActions, path: "\(path).\(name)", issues: &issues)
        }
        let up = side(settings.up, "up")
        let down = side(settings.down, "down")
        guard let up, let down else { return nil }
        return .keys(up: up, down: down)
    }
}
