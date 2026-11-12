import MoshammerConfig
import TerminalCore

/// What the non-blocking clipboard prompt shows. Sizes only, never content.
public struct ClipboardPrompt: Equatable, Sendable, Identifiable {
    /// Changes with every request, so a replaced request re-renders the prompt.
    public let id: Int
    /// The profile's host, as the user wrote it.
    public var host: String
    public var characterCount: Int

    /// "dev.example.com wants to copy 120 characters to the clipboard."
    public var message: String {
        "\(host) wants to copy \(ClipboardGate.countText(characterCount)) to the clipboard."
    }
}

public enum ClipboardAnswer: Equatable, Sendable {
    case allowOnce
    /// Allow, and set the profile's `clipboard_osc52` to `allow`.
    case allowAlways
    case deny
}

/// The OSC 52 set-clipboard rules of one session (PLAN M7), without any UI or pasteboard:
/// the app passes in the engine's `.clipboardWrite` events and does what comes back.
///
/// - **Text only, bounded.** A request is refused when it is a clear request (no payload),
///   empty, larger than `maxBytes` (1 MiB decoded), not valid UTF-8, or contains a NUL.
///   Nothing is stripped from accepted text.
/// - **`deny`**: ignored; the first refusal of a session is reported once (for a toast).
/// - **`allow`**: written at once, also from a session that is not on screen: the user
///   trusted this host. The toast only shows for the visible session.
/// - **`ask`**: one prompt at a time. A new request while one is waiting *replaces* it
///   (latest wins), so a program that copies repeatedly (Neovim yanks) cannot stack
///   prompts. While the session is not presentable (another session is on screen, the home
///   screen is, or the app lock covers the app) the request is *held* and the prompt
///   appears when the session is next shown; a held request older than `holdLimit` is
///   dropped instead, because a prompt about something from long ago means nothing.
/// - Clipboard *read* requests never get here: the engine does not report them.
///
/// Nothing in here logs, and no text is kept longer than the one pending request.
public struct ClipboardGate: Sendable {
    public enum Rejection: Equatable, Sendable {
        /// OSC 52 with an empty payload asks to clear the clipboard. Not honoured.
        case clearRequest
        case tooLarge(bytes: Int)
        case containsNUL
        case notText
        /// The profile says `deny`. `firstTime` is set once per session.
        case denied(firstTime: Bool)
    }

    public enum Outcome: Equatable, Sendable {
        /// Put this text on the pasteboard.
        case write(String)
        /// Show (or update) the prompt; the text waits in the gate.
        case prompt(ClipboardPrompt)
        /// Kept until the session is presentable.
        case held
        case rejected(Rejection)
    }

    public struct Resolution: Equatable, Sendable {
        /// The text to put on the pasteboard, when allowed.
        public var text: String?
        /// Save `clipboard_osc52 = "allow"` for the profile.
        public var persistAllow: Bool
    }

    /// 1 MiB of decoded text.
    public static let defaultMaxBytes = 1 << 20
    public static let defaultHoldLimit: Duration = .seconds(600)

    public private(set) var policy: ClipboardPolicy
    public let host: String
    public let maxBytes: Int
    public let holdLimit: Duration

    private var pending: (text: String, at: ContinuousClock.Instant)?
    private var isPrompting = false
    private var promptCounter = 0
    private var deniedOnce = false

    public init(
        policy: ClipboardPolicy, host: String, maxBytes: Int = ClipboardGate.defaultMaxBytes,
        holdLimit: Duration = ClipboardGate.defaultHoldLimit
    ) {
        self.policy = policy
        self.host = host
        self.maxBytes = maxBytes
        self.holdLimit = holdLimit
    }

    /// The prompt on screen, if any.
    public var prompt: ClipboardPrompt? {
        guard isPrompting, let pending else { return nil }
        return ClipboardPrompt(id: promptCounter, host: host, characterCount: pending.text.count)
    }

    /// A request waits for the session to be shown (for the switcher's badge).
    public var hasHeldRequest: Bool { pending != nil && !isPrompting }

    /// The policy changed (the user chose "Always" in another session of the same profile,
    /// or edited the config). A waiting request is resolved by the new policy.
    public mutating func setPolicy(_ new: ClipboardPolicy) -> Resolution {
        policy = new
        guard let waiting = pending, new != .ask else { return Resolution(text: nil, persistAllow: false) }
        pending = nil
        isPrompting = false
        return Resolution(text: new == .allow ? waiting.text : nil, persistAllow: false)
    }

    /// An OSC 52 write from the engine.
    /// - Parameter presentable: this session is on screen and the app is not covered.
    public mutating func receive(
        _ write: TerminalClipboardWrite, presentable: Bool, now: ContinuousClock.Instant
    ) -> Outcome {
        guard let payload = write.payload, !payload.isEmpty else { return .rejected(.clearRequest) }
        guard payload.count <= maxBytes else { return .rejected(.tooLarge(bytes: payload.count)) }
        guard !payload.contains(0) else { return .rejected(.containsNUL) }
        guard let text = String(validatingUTF8Bytes: payload) else { return .rejected(.notText) }

        switch policy {
        case .deny:
            let first = !deniedOnce
            deniedOnce = true
            return .rejected(.denied(firstTime: first))
        case .allow:
            return .write(text)
        case .ask:
            // Latest wins, whether a prompt is up or the request is held.
            pending = (text, now)
            promptCounter += 1
            guard presentable else {
                isPrompting = false
                return .held
            }
            isPrompting = true
            return .prompt(ClipboardPrompt(id: promptCounter, host: host, characterCount: text.count))
        }
    }

    /// The session came on screen (or the lock opened). Returns the prompt for a held
    /// request, if there is a fresh one.
    public mutating func becamePresentable(now: ContinuousClock.Instant) -> ClipboardPrompt? {
        guard let waiting = pending else { return nil }
        if !isPrompting, now - waiting.at > holdLimit {
            pending = nil
            return nil
        }
        isPrompting = true
        return prompt
    }

    /// The session left the screen (or the lock closed) with the prompt unanswered: the
    /// request goes back to being held.
    public mutating func becameHidden() {
        isPrompting = false
    }

    /// The user's answer to the prompt.
    public mutating func answer(_ answer: ClipboardAnswer) -> Resolution {
        guard isPrompting, let waiting = pending else { return Resolution(text: nil, persistAllow: false) }
        pending = nil
        isPrompting = false
        switch answer {
        case .allowOnce:
            return Resolution(text: waiting.text, persistAllow: false)
        case .allowAlways:
            policy = .allow
            return Resolution(text: waiting.text, persistAllow: true)
        case .deny:
            return Resolution(text: nil, persistAllow: false)
        }
    }

    // MARK: Texts

    /// "1 character", "120 characters".
    public static func countText(_ count: Int) -> String {
        count == 1 ? "1 character" : "\(count) characters"
    }

    /// The toast after a write: sizes only, no preview of the text.
    public static func copiedToast(characterCount: Int) -> String {
        "Copied \(countText(characterCount))"
    }

    /// The toast for a refused request, when one is worth showing.
    public static func toast(for rejection: Rejection) -> String? {
        switch rejection {
        case .clearRequest: nil
        case .tooLarge: "Clipboard request ignored: larger than 1 MiB."
        case .containsNUL, .notText: "Clipboard request ignored: not plain text."
        case .denied(firstTime: true): "This host may not set the clipboard (profile setting)."
        case .denied(firstTime: false): nil
        }
    }
}

extension String {
    /// The bytes as text when they are valid UTF-8, else `nil` (nothing is replaced).
    init?(validatingUTF8Bytes bytes: [UInt8]) {
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        self = text
    }
}
