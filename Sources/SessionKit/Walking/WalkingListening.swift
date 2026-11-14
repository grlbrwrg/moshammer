import Foundation

/// Tells a voice from what else is in the microphone, by loudness alone: a voice is a level
/// clearly above the quietest the microphone has given so far, for a few levels in a row.
/// So the same rule holds in a quiet room and beside a road.
public struct WalkingVoiceGate: Hashable, Sendable {
    /// A level (`VoiceLevelMeter`, 0…1) this far above the quietest so far is a voice.
    public var margin: Double
    /// How much the "quietest so far" rises with every level given, so that it follows
    /// surroundings that get louder.
    public var floorRise: Double
    /// This many levels in a row make a voice; one alone is a step or a click.
    public var run: Int
    private var floor: Double?
    private var count = 0

    public init(margin: Double = 0.06, floorRise: Double = 0.0005, run: Int = 2) {
        self.margin = margin
        self.floorRise = floorRise
        self.run = run
    }

    /// The microphone's level right now, 0…1; about ten times a second. `true` while a
    /// voice is on.
    public mutating func isVoice(level: Double) -> Bool {
        let floor = min((self.floor ?? level) + self.floorRise, level)
        self.floor = floor
        if level >= floor + self.margin {
            self.count += 1
        } else {
            self.count = 0
        }
        return self.count >= self.run
    }
}

/// When one stretch of listening ends (ADR 0023): nobody presses a key on a walk, so the
/// end of what was said is found by silence.
///
/// - Nothing within the window: over, with an empty transcript.
/// - Once the user spoke: over when they were silent for `pause`.
/// - Never longer than `maxLength`.
///
/// Silence is judged by the microphone's level (`sound`), not by the recogniser: on the
/// device its words arrive in bursts, the first about 4 s after the microphone opened, and
/// the rest only when the microphone is closed. Going by the transcript cut every longer
/// message 1.6 s after that first burst. The transcript still counts as a sign of speech
/// (for a microphone whose level says nothing), and it bounds what the level may claim: a
/// level that stays up without words following is noise. What a voice is:
/// `WalkingVoiceGate`.
public struct WalkingListening: Sendable {
    public struct Configuration: Hashable, Sendable {
        /// Silence that ends a message. Long enough to think between two sentences.
        public var pause: Double = 2
        /// A message is cut here.
        public var maxLength: Double = 60
        public var gate = WalkingVoiceGate()
        /// How long the recogniser may take to report words after they were said.
        public var wordLag: Double = 10

        public init() {}
    }

    public var configuration: Configuration
    private let start: Double
    private let window: Double
    private var transcript = ""
    private var lastChange: Double?
    private var lastVoice: Double?
    private var gate: WalkingVoiceGate

    /// - Parameter window: how long to wait for the first word.
    public init(window: Double, time: Double, configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.gate = configuration.gate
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

    /// The user is speaking right now, known from elsewhere (they talked over a read-out).
    public mutating func spoke(time: Double) {
        self.lastVoice = time
    }

    /// The microphone's level right now, 0…1; about ten times a second.
    public mutating func sound(level: Double, time: Double) {
        if self.gate.isVoice(level: level) { self.lastVoice = time }
    }

    /// A voice was picked up, whether or not words have arrived for it.
    public var heardVoice: Bool { self.lastVoice != nil }

    /// When `result` wants to be asked next.
    public var deadline: Double {
        let lag = self.configuration.wordLag
        // Up to here a level may pass for a voice without new words to show for it.
        let credible = self.lastChange.map { $0 + lag } ?? self.start + self.window + lag
        let voice = self.lastVoice.map { min($0, credible) }
        let end: Double
        switch (self.lastChange, voice) {
        case (let change?, let voice?): end = max(change, voice) + self.configuration.pause
        case (let change?, nil): end = change + self.configuration.pause
        case (nil, let voice?): end = voice + self.configuration.pause
        case (nil, nil): end = self.start + self.window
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
