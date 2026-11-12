import MoshammerConfig

/// The text of one dictation as the recogniser reports it (PLAN M8).
///
/// The recogniser sends each phrase one or more times: *volatile* results are tentative
/// and replace each other; one *final* result ends the phrase, after which the recogniser
/// moves on to the next stretch of audio. So:
/// - a volatile result replaces the volatile text,
/// - a final result is appended to the finalised text and clears the volatile text,
/// - when capture stops without a final result (interruption, time-out, language switch
///   that fails to finalise), `sealVolatile()` keeps the tentative words rather than
///   dropping what the user saw on screen.
///
/// Segments are kept as the recogniser wrote them, in the language it heard: nothing is
/// translated or re-punctuated. Segments are joined with one space when neither side
/// brings whitespace; `VoiceText.normalized` then collapses whitespace.
public struct VoiceTranscript: Hashable, Sendable {
    /// Finalised segments, joined.
    public private(set) var finalized = ""
    /// The tentative text of the phrase being spoken.
    public private(set) var volatile = ""

    public init() {}

    public var isEmpty: Bool { text.isEmpty }

    /// The whole transcript, post-processed for sending (see `VoiceText.normalized`).
    public var text: String { VoiceText.normalized(Self.join(finalized, volatile)) }

    /// The finalised part as shown in the overlay (solid).
    public var displayFinalized: String { VoiceText.normalized(finalized) }
    /// The tentative part as shown in the overlay (greyed).
    public var displayVolatile: String { VoiceText.normalized(volatile) }

    public mutating func apply(_ segment: String, isFinal: Bool) {
        if isFinal {
            finalized = Self.join(finalized, segment)
            volatile = ""
        } else {
            volatile = segment
        }
    }

    /// Makes the tentative text part of the transcript.
    public mutating func sealVolatile() {
        guard !volatile.isEmpty else { return }
        finalized = Self.join(finalized, volatile)
        volatile = ""
    }

    public mutating func reset() {
        finalized = ""
        volatile = ""
    }

    private static func join(_ head: String, _ tail: String) -> String {
        guard let last = head.last, let first = tail.first else { return head + tail }
        return last.isWhitespace || first.isWhitespace ? head + tail : head + " " + tail
    }
}

/// Post-processing of dictated text. Deliberately small and predictable: whitespace and
/// control characters only. Words, punctuation, capitalisation and language are left as
/// the recogniser (or the user, in the review field) wrote them.
public enum VoiceText {
    /// Recogniser output: control characters removed, every run of whitespace (including
    /// line breaks) collapsed to one space, trimmed.
    public static func normalized(_ raw: String) -> String {
        var out = ""
        var pendingSpace = false
        for character in raw {
            if character.isWhitespace || character.isNewline {
                pendingSpace = !out.isEmpty
            } else if isControl(character) {
                continue
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(character)
            }
        }
        return out
    }

    /// Text edited in the review field: line endings become `\n`, control characters
    /// (other than line breaks; tabs become spaces) are removed, and whitespace at both
    /// ends is trimmed (unless `trimming` is off). Inner spacing and line breaks stay as
    /// typed.
    public static func reviewed(_ raw: String, trimming: Bool = true) -> String {
        var out = ""
        for character in raw {
            if character.isNewline {
                out.append("\n")
            } else if character == "\t" {
                out.append(" ")
            } else if !isControl(character) {
                out.append(character)
            }
        }
        guard trimming else { return out }
        var view = Substring(out)
        while let first = view.first, first.isWhitespace { view.removeFirst() }
        while let last = view.last, last.isWhitespace { view.removeLast() }
        return String(view)
    }

    /// Line breaks replaced by single spaces (for a terminal without bracketed paste,
    /// where a line break would run the line before it).
    public static func singleLine(_ text: String) -> String {
        normalized(text)
    }

    /// C0/C1 control characters and DEL. Escape in particular must never reach the
    /// terminal from dictated text.
    private static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }
}

extension VoiceLanguage {
    /// The other language of the DE/EN toggle.
    public var toggled: VoiceLanguage {
        switch self {
        case .de: .en
        case .en: .de
        }
    }

    /// "DE" / "EN": the key bar and overlay label.
    public var shortLabel: String {
        switch self {
        case .de: "DE"
        case .en: "EN"
        }
    }

    /// The language's own name.
    public var displayName: String {
        switch self {
        case .de: "Deutsch"
        case .en: "English"
        }
    }

    /// The language's English name, for messages ("Download the German speech model?").
    public var englishName: String {
        switch self {
        case .de: "German"
        case .en: "English"
        }
    }

    /// The locale asked of the recogniser. The recogniser may answer with a near
    /// equivalent of the same language.
    public var localeIdentifier: String {
        switch self {
        case .de: "de-DE"
        case .en: "en-US"
        }
    }

    /// The ISO 639 language code (to check the recogniser's answer).
    public var languageCode: String { rawValue }
}
