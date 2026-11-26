import Foundation

/// Hears "stop" while the app speaks (ADR 0027): the word that ends a read-out.
///
/// The recogniser alone is too slow for that. On the device its words arrive in bursts,
/// seconds after they were said, or only when it is told that the audio is over. So the
/// microphone's level says when there was a sound (`sound`), the recogniser is then asked
/// for what it has heard so far, and `isStop` judges its answer.
///
/// A sound alone stops nothing: wind, steps and a cough make the recogniser work for a
/// moment and the read-out goes on.
public struct WalkingStopWord: Sendable {
    public struct Configuration: Hashable, Sendable {
        /// What a sound is. Sensitive on purpose: a sound that is none costs one question
        /// to the recogniser.
        public var gate = WalkingVoiceGate()
        /// A sound is over when the level was down for this long. Longer than the gap
        /// before the "p" of "stop".
        public var quiet: Double = 0.3
        /// A sound that goes on (wind, someone talking) is asked about this often.
        public var interval: Double = 1.5
        /// After a sound is over the recogniser is asked once more, this much later: at
        /// the first asking it may not have taken all of the sound yet.
        public var again: Double = 0.8

        public init() {}
    }

    /// At most this many words in one answer of the recogniser, "stop" the last of them:
    /// "Stop.", "Okay, stop.", "Stop, stop!". A sentence that ends in "stop" is talk.
    static let longest = 3

    public var configuration: Configuration
    private var gate: WalkingVoiceGate
    /// When the sound began that the recogniser was not asked about yet.
    private var since: Double?
    private var lastSound: Double?
    /// When to ask once more.
    private var askAgain: Double?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.gate = configuration.gate
    }

    /// The microphone's level right now, 0…1; about ten times a second. `true`: ask the
    /// recogniser for what it has heard so far.
    public mutating func sound(level: Double, time: Double) -> Bool {
        if self.gate.isVoice(level: level) {
            if self.since == nil { self.since = time }
            self.lastSound = time
            self.askAgain = nil
        }
        if let since = self.since, let last = self.lastSound {
            if time - last >= self.configuration.quiet {
                self.since = nil
                self.askAgain = time + self.configuration.again
                return true
            }
            if time - since >= self.configuration.interval {
                // The sound goes on; its end is asked about as well.
                self.since = time
                return true
            }
        }
        if let again = self.askAgain, time >= again {
            self.askAgain = nil
            return true
        }
        return false
    }

    /// Whether one answer of the recogniser (the text of one result, tentative or final)
    /// is the stop word.
    public static func isStop(_ text: String) -> Bool {
        let words = WalkingCoordinator.words(text)
        return words.last == "stop" && words.count <= Self.longest
    }

    /// How many words an answer has: for the walk's log, which does not hold what was
    /// heard while the app spoke.
    public static func wordCount(_ text: String) -> Int {
        WalkingCoordinator.words(text).count
    }
}
