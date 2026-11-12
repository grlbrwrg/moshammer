import MoshammerConfig
import TerminalCore

/// What a finished dictation sends: text, then optionally Enter.
public struct VoiceSendPlan: Hashable, Sendable {
    public var text: String
    public var enter: Bool

    public init(text: String, enter: Bool) {
        self.text = text
        self.enter = enter
    }

    /// The plan for recogniser output in an auto-send mode; `nil` for `review` (the user
    /// decides in the review field) and for an empty transcript.
    ///
    /// - `auto_send`: the text and one trailing space, so that the next dictation or typed
    ///   word does not stick to it. No Enter.
    /// - `auto_send_enter`: the text, then Enter.
    public static func automatic(transcript: String, mode: VoiceMode) -> VoiceSendPlan? {
        let text = VoiceText.normalized(transcript)
        guard !text.isEmpty else { return nil }
        switch mode {
        case .review: return nil
        case .autoSend: return VoiceSendPlan(text: text + " ", enter: false)
        case .autoSendEnter: return VoiceSendPlan(text: text, enter: true)
        }
    }

    /// The plan for text sent from the review field; `nil` when nothing is left after
    /// trimming.
    public static func reviewed(_ raw: String, enter: Bool) -> VoiceSendPlan? {
        let text = VoiceText.reviewed(raw)
        return text.isEmpty ? nil : VoiceSendPlan(text: text, enter: enter)
    }
}

/// Turns a `VoiceSendPlan` into input effects, through the session's one `InputController`
/// (CLAUDE.md: no parallel input paths).
///
/// Dictated text goes out the way a confirmed paste does:
/// - The remote program enabled bracketed paste (mode 2004; Claude Code, modern shells):
///   the text is wrapped in the paste markers, so line breaks inside it are text, not
///   Enter.
/// - It did not: line breaks are replaced by spaces first. A dictation never runs a line
///   by itself; only the plan's explicit Enter does.
///
/// Sticky modifiers are neither applied nor consumed (the paste rule): an armed or locked
/// Ctrl cannot turn the text into control characters, and it does not turn the final
/// Enter into Ctrl+Enter. Control characters never occur in the text (`VoiceText`), so it
/// cannot contain the paste end marker.
///
/// The paste confirmation is not asked: the text is the user's own speech, shown on
/// screen (and in `review` mode approved) before it is sent.
public enum VoiceSend {
    /// Between the text and Enter, so that a full-screen program reads the paste and the
    /// key press as two inputs.
    public static let enterDelay = Duration.milliseconds(40)

    public static func effects(for plan: VoiceSendPlan, with controller: InputController) -> [InputEffect] {
        var out: [InputEffect] = []
        let bracketed = isBracketedPasteActive(controller.encoder)
        let text = bracketed ? VoiceText.reviewed(plan.text, trimming: false) : flattened(plan.text)
        if !text.isEmpty, case .send(let effects) = controller.paste(text, confirmed: true) {
            out += effects
        }
        if plan.enter {
            // A sequence step is sent verbatim: no sticky modifiers.
            var verbatim = controller
            let enter = verbatim.perform(.sequence([.key(KeyEvent(.enter))]), at: 0)
            if !out.isEmpty, !enter.isEmpty { out.append(.delay(enterDelay)) }
            out += enter
        }
        return out
    }

    /// Whether the encoder currently wraps pastes in the bracketed-paste markers.
    static func isBracketedPasteActive(_ encoder: any TerminalInputEncoder) -> Bool {
        encoder.encodePaste("x").starts(with: Array("\u{1b}[200~".utf8))
    }

    /// One line, keeping a trailing space the plan asked for.
    private static func flattened(_ text: String) -> String {
        let line = VoiceText.singleLine(text)
        return !line.isEmpty && text.last == " " ? line + " " : line
    }
}

/// The DE/EN toggle's change to the config ("remembered per profile", PLAN M8).
public enum VoiceLanguageSetting {
    /// `configuration` with the profile's `voice.language` set; `nil` when there is no
    /// such profile or it already has that language (nothing to save).
    public static func setting(
        _ language: VoiceLanguage, forProfile id: String, in configuration: Configuration
    ) -> Configuration? {
        guard let index = configuration.profiles.firstIndex(where: { $0.id == id }),
            configuration.profiles[index].voice.language != language
        else { return nil }
        var new = configuration
        new.profiles[index].voice.language = language
        return new
    }
}
