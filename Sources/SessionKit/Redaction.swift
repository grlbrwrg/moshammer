/// Values that carry terminal content (a dictated transcript, a clipboard payload) have no
/// business in a log (CLAUDE.md, Security). Nothing in the app logs them; these
/// descriptions make sure a `print("\(value)")` or `dump(value)` added later while
/// debugging cannot either: description, debug description and mirror show sizes only.

extension VoiceTranscript: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "VoiceTranscript(<redacted, \(finalized.count) + \(volatile.count) characters>)"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

extension VoiceSendPlan: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "VoiceSendPlan(<redacted, \(text.count) characters>, enter: \(enter))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

extension VoicePhase: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .idle: "idle"
        case .requestingPermission: "requestingPermission"
        case .checkingAssets: "checkingAssets"
        case .confirmingDownload: "confirmingDownload"
        case .downloading(let fraction): "downloading(\(fraction))"
        case .starting: "starting"
        case .listening: "listening"
        case .finishing(let reason): "finishing(\(reason))"
        case .review(let text): "review(<redacted, \(text.count) characters>)"
        case .failed(let failure): "failed(\(failure))"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .enum) }
}

extension ClipboardGate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ClipboardGate(policy: \(policy), waiting: \(hasHeldRequest || prompt != nil ? "<redacted>" : "nothing"))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

extension ClipboardGate.Resolution: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        let text = self.text.map { "<redacted, \($0.count) characters>" } ?? "nil"
        return "Resolution(text: \(text), persistAllow: \(persistAllow))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

extension ClipboardGate.Outcome: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .write(let text): "write(<redacted, \(text.count) characters>)"
        case .prompt(let prompt): "prompt(\(prompt.characterCount) characters)"
        case .held: "held"
        case .rejected(let rejection): "rejected(\(rejection))"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .enum) }
}
