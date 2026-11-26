/// A string enum stored in the config file. `allowedValues` feeds "unknown value" errors.
public protocol ConfigEnum: RawRepresentable, CaseIterable, Sendable, Equatable where RawValue == String {}

extension ConfigEnum {
    static var allowedValues: [String] { allCases.map(\.rawValue) }
}

public enum TransportKind: String, ConfigEnum {
    case ssh, mosh
}

/// One fixed scroll mode per profile (ADR 0003).
public enum ScrollMode: String, ConfigEnum {
    /// SGR mouse-wheel events (Zellij, Neovim, less with mouse support).
    case wheel
    /// The profile's `up`/`down` actions, sent once per step.
    case keys
    /// Local scrollback of the terminal engine. SSH only: Mosh has none.
    case scrollback
}

/// What to do with an OSC 52 *set clipboard* request. Read requests are never honoured.
public enum ClipboardPolicy: String, ConfigEnum {
    case allow, ask, deny
}

public enum VoiceLanguage: String, ConfigEnum {
    case de, en
}

/// What happens with the transcript when a dictation ends. New profiles send at once
/// (`auto_send`); `review` is the opt-in.
public enum VoiceMode: String, ConfigEnum {
    /// Show the transcript in an editable field before sending.
    case review
    /// Send the transcript as typed text, without Enter.
    case autoSend = "auto_send"
    /// Send the transcript followed by Enter.
    case autoSendEnter = "auto_send_enter"
}

/// How the key bar's mic key starts and ends a dictation.
public enum VoiceActivation: String, ConfigEnum {
    /// Tap to start, tap again to stop.
    case toggle
    /// Hold the key to talk; releasing it ends the dictation.
    case pushToTalk = "push_to_talk"
}

/// Local echo over Mosh: whether typed characters are shown before the server confirms
/// them (`prediction` in `[profiles.mosh]`).
public enum MoshPredictionMode: String, ConfigEnum {
    /// Only while the connection is slow enough for it to be felt.
    case adaptive
    case always
    case never
}

/// When saying "stop" ends walking mode's read-out (`app.walking_talk_over`, ADR 0027).
public enum WalkingTalkOver: String, ConfigEnum {
    /// With headphones only: on the speaker the microphone hears the read-out itself.
    case headphones
    case always
    case off
}

public enum LinkOpenMode: String, ConfigEnum {
    case inApp = "in_app"
    case system
    case copy
}

/// Sticky modifiers on the key bar (tap = one-shot, double tap = lock).
public enum StickyModifier: String, ConfigEnum {
    case ctrl, alt
}
