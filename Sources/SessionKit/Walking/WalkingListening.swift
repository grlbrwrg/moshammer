import Foundation

/// When one stretch of listening ends (ADR 0023): nobody presses a key on a walk, so the
/// end of what was said is found by silence.
///
/// - Nothing within the window: over, with an empty transcript.
/// - Once words came: over when nothing new came for `pause`.
/// - Never longer than `maxLength`.
///
/// "Nothing new" is judged by two things, because the recogniser alone is late: on the
/// device its words arrive in bursts, the first about 4 s after they were said. So the
/// microphone's level counts too (`sound`): a voice holds the listening open until the
/// recogniser has had time to report it. A level that stays high without any words
/// following (traffic) stops counting after `wordLag`.
public struct WalkingListening: Sendable {
    public struct Configuration: Hashable, Sendable {
        /// Silence that ends a message. Long enough for a breath between two sentences.
        public var pause: Double = 1.6
        /// A message is cut here.
        public var maxLength: Double = 60
        /// A level from here on (`VoiceLevelMeter`, 0…1) is taken for a voice.
        public var voiceLevel: Double = 0.4
        /// How long the recogniser may take to report words after they were said.
        public var wordLag: Double = 5

        public init() {}
    }

    public var configuration: Configuration
    private let start: Double
    private let window: Double
    private var transcript = ""
    private var lastChange: Double?
    private var lastVoice: Double?

    /// - Parameter window: how long to wait for the first word.
    public init(window: Double, time: Double, configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.start = time
        self.window = window
    }

    /// The recogniser's text so far (it grows and is corrected while the user speaks).
    public mutating func heard(_ transcript: String, time: Double) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != self.transcript else { return }
        self.transcript = text
        self.lastChange = time
    }

    /// The microphone's level right now, 0…1.
    public mutating func sound(level: Double, time: Double) {
        if level >= self.configuration.voiceLevel { self.lastVoice = time }
    }

    /// Something like a voice was picked up, whether or not words have arrived for it.
    public var heardVoice: Bool { self.lastVoice != nil }

    /// When `result` wants to be asked next.
    public var deadline: Double {
        let lag = self.configuration.wordLag
        let end: Double
        if let lastChange {
            // A voice after the last words extends the message, as long as words may
            // still follow it.
            let voice = min(self.lastVoice ?? lastChange, lastChange + lag)
            end = max(lastChange, voice) + self.configuration.pause
        } else if let lastVoice {
            // No words yet, but a voice: its words may still come. Not for ever: a level
            // that never becomes words is noise.
            end = min(max(self.start + self.window, lastVoice + lag), self.start + self.window + 2 * lag)
        } else {
            end = self.start + self.window
        }
        return min(end, self.start + self.configuration.maxLength)
    }

    /// The transcript once the listening is over, else `nil`.
    public func result(time: Double) -> String? {
        time >= self.deadline ? self.transcript : nil
    }
}

extension ZellijSessions {
    /// The session a startup command attaches to: `zellij attach -c work`, `zellij a
    /// 'my work'`, `zellij --session work`, also behind `exec`. `nil` when the command does
    /// something else; walking mode then has no Zellij session to look into.
    public static func sessionName(inStartupCommand command: String) -> String? {
        guard var words = shellWords(command) else { return nil }
        if words.first == "exec" { words.removeFirst() }
        guard let program = words.first, program == "zellij" || program.hasSuffix("/zellij") else { return nil }
        words.removeFirst()
        if let flag = words.firstIndex(where: { $0 == "--session" || $0 == "-s" }), flag + 1 < words.count {
            return words[flag + 1]
        }
        guard let verb = words.first, verb == "attach" || verb == "a" else { return nil }
        // `--index` and `options …` do not name a session; nothing we write uses them.
        let rest = words.dropFirst()
        if rest.contains("options") || rest.contains("--index") { return nil }
        return rest.first { !$0.hasPrefix("-") }
    }

    /// Splits a simple command line into words: single and double quotes, backslash
    /// outside quotes. `nil` when it has what a split cannot follow (`;`, `|`, `&`, `$`, a
    /// backquote, an open quote).
    static func shellWords(_ command: String) -> [String]? {
        var words: [String] = []
        var current: String?
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped {
                current = (current ?? "") + String(character)
                escaped = false
            } else if let open = quote {
                if character == open { quote = nil } else if open == "\"", "$`\\".contains(character) { return nil } else {
                    current = (current ?? "") + String(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                current = current ?? ""
            } else if character == "\\" {
                escaped = true
            } else if character.isWhitespace {
                if let word = current { words.append(word) }
                current = nil
            } else if ";|&$`<>()".contains(character) {
                return nil
            } else {
                current = (current ?? "") + String(character)
            }
        }
        guard quote == nil, !escaped else { return nil }
        if let word = current { words.append(word) }
        return words
    }
}
