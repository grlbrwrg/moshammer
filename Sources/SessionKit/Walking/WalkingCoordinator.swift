import Foundation

/// The conversation of walking mode (ADR 0023): what is said, when the microphone opens,
/// and which agent a spoken message goes to. No audio and no network in here; the app
/// carries out the `Output`s and reports back with `Input`s.
///
/// The rules:
/// - What an agent says is spoken as it arrives, with the agent's name first; agents wait
///   for each other.
/// - When an agent's turn is over and its words are spoken, the microphone opens for a
///   moment. What is said then goes to that agent.
/// - The button while an agent is being spoken skips the rest of its turn and opens the
///   microphone for it.
/// - The button opens the microphone at any other time; that message goes to the agent
///   last talked to. A message that begins with an agent's name goes to that agent.
/// - "repeat", "status" and "skip" are commands, when they are all that was said.
/// - A message is sent at once; with `readBack` it is repeated first and "cancel" or the
///   button drops it.
public struct WalkingCoordinator: Sendable {
    public struct Agent: Hashable, Sendable {
        /// Stable for the walk; the app maps it to a connection and a pane.
        public var id: String
        /// How the agent is called aloud, by the app and by the user.
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public struct Configuration: Hashable, Sendable {
        /// How long the microphone waits for speech to begin after a read-out.
        public var replyWindow: Double = 5
        /// The same after the button.
        public var buttonWindow: Double = 8
        /// Repeat a message before it is sent.
        public var readBack = false
        /// With `readBack`: how long "cancel" can be said after the repetition.
        public var cancelWindow: Double = 2

        public init() {}
    }

    public enum Input: Equatable, Sendable {
        case pane(agent: String, WalkingPaneWatcher.Event)
        case activity(agent: String, WalkingActivity)
        /// Something the app has to say itself ("Connection to dev lost").
        case notice(String)
        /// The utterance of the last `speak` ended (or was stopped by `stopSpeaking`).
        case speechFinished
        /// The listening asked for by the last `listen` ended: the transcript, empty when
        /// nothing was said in the window.
        case heard(String)
        /// Heard while the app itself was speaking, where the app can do that. Only "skip"
        /// is acted on.
        case heardWhileSpeaking(String)
        /// The headphone button, or the one on screen.
        case button
        /// The user started to talk while the app speaks (ADR 0025).
        case talkOver
    }

    public enum Cue: Equatable, Sendable {
        /// The microphone is open.
        case listening
        /// A message went out.
        case sent
        /// Nothing was sent: nothing heard, or cancelled.
        case dropped
    }

    public enum Output: Equatable, Sendable {
        /// `agent`: whose words these are, so that each agent can have its own voice;
        /// `nil` for the app's own.
        case speak(String, agent: String?)
        case stopSpeaking
        /// Open the microphone. The app answers with `heard`: after the end of what was
        /// said, or with an empty string when nothing began within `window` seconds.
        case listen(window: Double)
        /// End the listening now; `heard` follows with what there is.
        case stopListening
        /// Type `text` into the agent's pane and press Enter.
        case send(agent: String, text: String)
        case cue(Cue)
    }

    private struct Utterance: Equatable, Sendable {
        var text: String
        /// The agent that speaks; `nil` for the app's own words.
        var agent: String?
        /// Open the microphone afterwards.
        var invitesReply: Bool
        /// The agent's own words: more of them are added to it while it waits.
        var isReply = false
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case speaking(Utterance)
        /// `replyTo`: the agent that just spoke.
        case listening(replyTo: String?)
        /// Reading a message back, then waiting for "cancel".
        case readingBack(agent: String, text: String)
        case awaitingCancel(agent: String, text: String)
    }

    public var configuration: Configuration
    public private(set) var agents: [Agent]
    private var phase = Phase.idle
    private var queue: [Utterance] = []
    private var activities: [String: WalkingActivity] = [:]
    /// Agents with words in their turn so far.
    private var spoke: Set<String> = []
    /// Agents whose turn the user skipped: no more of it is spoken.
    private var skipped: Set<String> = []
    /// What each agent said in its turn so far, for "repeat".
    private var turnText: [String: String] = [:]
    /// The agent whose words were queued last; `nil` after anything else.
    private var lastSpeaker: String?
    /// The agent a message without a name goes to after the button.
    private var lastAddressed: String?
    /// The last read-out of an agent, for "repeat".
    private var lastReadOut: Utterance?
    /// `lastReadOut` is everything an agent said in a turn, not one stretch of it.
    private var lastReadOutIsWholeTurn = false
    /// The read-out the user talked over, until what they said is known.
    private var talkedOver: Utterance?

    public init(agents: [Agent], configuration: Configuration = Configuration()) {
        self.agents = agents
        self.configuration = configuration
        self.lastAddressed = agents.count == 1 ? agents[0].id : nil
    }

    public var isIdle: Bool { self.phase == .idle && self.queue.isEmpty }
    public var isListening: Bool {
        switch self.phase {
        case .listening, .awaitingCancel: return true
        default: return false
        }
    }

    public mutating func handle(_ input: Input) -> [Output] {
        switch input {
        case .pane(let id, let event):
            guard let agent = self.agent(id) else { return [] }
            switch event {
            case .said(let text):
                return self.said(text, by: agent)
            case .waiting:
                self.activities[id] = .askingPermission
                self.lastSpeaker = nil
                self.enqueue(Utterance(text: "\(agent.name) is waiting for you.", agent: id, invitesReply: false))
                return self.speakNextIfIdle()
            case .finished:
                return self.finished(agent)
            }

        case .activity(let id, let activity):
            self.activities[id] = activity
            return []

        case .notice(let text):
            self.lastSpeaker = nil
            self.enqueue(Utterance(text: text, agent: nil, invitesReply: false))
            return self.speakNextIfIdle()

        case .speechFinished:
            switch self.phase {
            case .speaking(let utterance):
                if utterance.isReply, self.lastReadOut?.agent != utterance.agent || !self.lastReadOutIsWholeTurn {
                    self.lastReadOut = utterance
                    self.lastReadOutIsWholeTurn = false
                }
                if utterance.invitesReply {
                    self.phase = .listening(replyTo: utterance.agent)
                    return [.cue(.listening), .listen(window: self.configuration.replyWindow)]
                }
                self.phase = .idle
                return self.speakNextIfIdle()
            case .readingBack(let agent, let text):
                self.phase = .awaitingCancel(agent: agent, text: text)
                return [.listen(window: self.configuration.cancelWindow)]
            default:
                return []
            }

        case .heard(let transcript):
            switch self.phase {
            case .listening(let replyTo):
                self.phase = .idle
                if let interrupted = self.talkedOver {
                    self.talkedOver = nil
                    if Self.words(transcript).isEmpty {
                        // Nobody spoke after all: the read-out again, from its start.
                        self.queue.insert(interrupted, at: 0)
                        return self.speakNextIfIdle()
                    }
                    if let agent = interrupted.agent, interrupted.isReply {
                        // The rest of that turn is not wanted either.
                        if self.spoke.contains(agent) { self.skipped.insert(agent) }
                        self.queue.removeAll { $0.agent == agent && $0.isReply }
                    }
                }
                return self.interpret(transcript, replyTo: replyTo)
            case .awaitingCancel(let agent, let text):
                self.phase = .idle
                if Self.words(transcript) == ["cancel"] {
                    return [.cue(.dropped)] + self.speakNextIfIdle()
                }
                return self.deliver(text, to: agent)
            default:
                return []
            }

        case .heardWhileSpeaking(let transcript):
            guard case .speaking = self.phase, Self.command(Self.words(transcript)) == .skip else { return [] }
            return [.stopSpeaking]

        case .talkOver:
            // What is spoken stops and the user is heard out: a reply to the agent that
            // spoke, or after the app's own words a message like one after the button.
            // Not while a message is read back: there only "cancel" counts.
            //
            // Whether the rest of the agent's turn is dropped is decided when the words
            // are in: a noise that passed for a voice must not cost the read-out.
            guard case .speaking(var utterance) = self.phase else { return [] }
            self.talkedOver = utterance
            utterance.invitesReply = true
            self.phase = .speaking(utterance)
            return [.stopSpeaking]

        case .button:
            if case .speaking = self.phase {} else if case .listening = self.phase {} else { self.talkedOver = nil }
            switch self.phase {
            case .idle:
                self.phase = .listening(replyTo: nil)
                return [.cue(.listening), .listen(window: self.configuration.buttonWindow)]
            case .speaking(var utterance):
                // Skip. `speechFinished` follows.
                if let agent = utterance.agent, utterance.isReply {
                    // The rest of this turn is not wanted either, and the user has
                    // something to say to that agent.
                    if self.spoke.contains(agent) { self.skipped.insert(agent) }
                    self.queue.removeAll { $0.agent == agent && $0.isReply }
                    utterance.invitesReply = true
                    self.phase = .speaking(utterance)
                }
                return [.stopSpeaking]
            case .listening:
                return [.stopListening]
            case .readingBack:
                self.phase = .idle
                return [.stopSpeaking, .cue(.dropped)] + self.speakNextIfIdle()
            case .awaitingCancel:
                self.phase = .idle
                return [.stopListening, .cue(.dropped)] + self.speakNextIfIdle()
            }
        }
    }

    // MARK: - What the agents say

    private mutating func said(_ text: String, by agent: Agent) -> [Output] {
        let id = agent.id
        guard !self.skipped.contains(id) else { return [] }
        self.turnText[id] = self.turnText[id].map { $0 + " " + text } ?? text
        if let last = self.queue.indices.last, self.queue[last].agent == id, self.queue[last].isReply {
            self.queue[last].text += " " + text
        } else {
            // The name again after someone else, and at the start of each turn.
            let named = self.lastSpeaker == id && self.spoke.contains(id)
            self.enqueue(Utterance(
                text: named ? text : "\(agent.name): \(text)", agent: id, invitesReply: false, isReply: true))
        }
        self.lastSpeaker = id
        self.spoke.insert(id)
        return self.speakNextIfIdle()
    }

    /// The agent's turn is over: the microphone opens after its last words.
    private mutating func finished(_ agent: Agent) -> [Output] {
        let id = agent.id
        let wasSkipped = self.skipped.remove(id) != nil
        let spoke = self.spoke.remove(id) != nil
        if let text = self.turnText.removeValue(forKey: id) {
            self.lastReadOut = Utterance(text: "\(agent.name): \(text)", agent: id, invitesReply: true, isReply: true)
            self.lastReadOutIsWholeTurn = true
        }
        if self.lastSpeaker == id { self.lastSpeaker = nil }

        if let waiting = self.queue.lastIndex(where: { $0.agent == id && $0.isReply }) {
            self.queue[waiting].invitesReply = true
            return self.speakNextIfIdle()
        }
        if case .speaking(var utterance) = self.phase, utterance.agent == id, utterance.isReply {
            utterance.invitesReply = true
            self.phase = .speaking(utterance)
            return []
        }
        if spoke, !wasSkipped, self.phase == .idle, self.queue.isEmpty {
            // Its words are already spoken.
            self.phase = .listening(replyTo: id)
            return [.cue(.listening), .listen(window: self.configuration.replyWindow)]
        }
        self.enqueue(Utterance(text: "\(agent.name) finished.", agent: id, invitesReply: true))
        return self.speakNextIfIdle()
    }

    // MARK: - What was said

    enum Command: Equatable { case `repeat`, status, skip }

    static func command(_ words: [String]) -> Command? {
        switch words {
        case ["repeat"], ["again"], ["say", "again"], ["say", "that", "again"]: return .repeat
        case ["status"]: return .status
        case ["skip"], ["stop"], ["next"], ["understood"], ["got", "it"], ["okay"], ["ok"]: return .skip
        default: return nil
        }
    }

    /// Lowercased words without punctuation: what names and commands are compared by.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    private mutating func interpret(_ transcript: String, replyTo: String?) -> [Output] {
        let words = Self.words(transcript)
        guard !words.isEmpty else {
            return [.cue(.dropped)] + self.speakNextIfIdle()
        }
        if let command = Self.command(words) {
            switch command {
            case .skip:
                return self.speakNextIfIdle()
            case .repeat:
                if let utterance = self.lastReadOut {
                    self.queue.insert(utterance, at: 0)
                } else {
                    self.queue.insert(Utterance(text: "Nothing to repeat.", agent: nil, invitesReply: false), at: 0)
                }
                return self.speakNextIfIdle()
            case .status:
                self.queue.insert(Utterance(text: self.statusText, agent: nil, invitesReply: false), at: 0)
                return self.speakNextIfIdle()
            }
        }

        var target = replyTo ?? self.lastAddressed
        var message = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if let (named, rest) = self.leadingName(in: transcript) {
            target = named.id
            message = rest
            if rest.isEmpty {
                // Only the name: that agent is next, and the microphone opens again.
                self.lastAddressed = named.id
                self.phase = .listening(replyTo: named.id)
                return [.cue(.listening), .listen(window: self.configuration.buttonWindow)]
            }
        }
        guard let target, self.agent(target) != nil else {
            let names = self.agents.map(\.name).joined(separator: ", ")
            self.lastSpeaker = nil
            self.queue.insert(
                Utterance(text: "Say the agent's name first: \(names).", agent: nil, invitesReply: false), at: 0)
            return [.cue(.dropped)] + self.speakNextIfIdle()
        }
        if self.configuration.readBack, let agent = self.agent(target) {
            self.phase = .readingBack(agent: target, text: message)
            return [.speak("To \(agent.name): \(message)", agent: nil)]
        }
        return self.deliver(message, to: target)
    }

    private mutating func deliver(_ message: String, to agent: String) -> [Output] {
        self.lastAddressed = agent
        return [.send(agent: agent, text: WalkingMessage.outgoing(message)), .cue(.sent)] + self.speakNextIfIdle()
    }

    /// The agent whose name the transcript begins with, and the rest. The longest name
    /// wins ("back end two" before "back end").
    ///
    /// Names are compared as letters and digits run together, so that a recogniser's
    /// spelling does not matter: "PM" is also heard as "P.M." or "p m", "Backend" as
    /// "back end".
    private func leadingName(in transcript: String) -> (Agent, String)? {
        let spoken = Self.words(transcript)
        var best: (agent: Agent, words: Int, length: Int)?
        for agent in self.agents {
            let name = Self.words(agent.name).joined()
            guard !name.isEmpty else { continue }
            var joined = ""
            for (index, word) in spoken.enumerated() {
                joined += word
                guard name.hasPrefix(joined) else { break }
                if joined == name {
                    if best == nil || name.count > best!.length { best = (agent, index + 1, name.count) }
                    break
                }
            }
        }
        guard let best else { return nil }
        // Drop as many words from the original text, keeping its spelling.
        var rest = Substring(transcript)
        for _ in 0..<best.words {
            rest = rest.drop(while: { !($0.isLetter || $0.isNumber) })
            rest = rest.drop(while: { $0.isLetter || $0.isNumber })
        }
        rest = rest.drop(while: { !($0.isLetter || $0.isNumber) })
        return (best.agent, String(rest).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var statusText: String {
        guard !self.agents.isEmpty else { return "No agents." }
        return self.agents.map { agent in
            switch self.activities[agent.id] ?? .idle {
            case .working: return "\(agent.name) is working."
            case .askingPermission: return "\(agent.name) is waiting for permission."
            case .idle: return "\(agent.name) is idle."
            }
        }.joined(separator: " ")
    }

    // MARK: - Queue

    private func agent(_ id: String) -> Agent? {
        self.agents.first { $0.id == id }
    }

    private mutating func enqueue(_ utterance: Utterance) {
        // A walk is not a log: more than a handful waiting means the oldest are stale.
        if self.queue.count >= 8 { self.queue.removeFirst() }
        self.queue.append(utterance)
    }

    private mutating func speakNextIfIdle() -> [Output] {
        guard self.phase == .idle, !self.queue.isEmpty else { return [] }
        let next = self.queue.removeFirst()
        self.phase = .speaking(next)
        return [.speak(next.text, agent: next.agent)]
    }
}
