#if canImport(UIKit) && canImport(Speech)
import Foundation
import MoshammerConfig
import SessionKit
import Transport
import UIKit

/// One walk (ADR 0023): follows the chosen panes over a side channel per host
/// (`WalkingFeed` on an `SSHWalkingHost`), lets `WalkingCoordinator` decide what is said
/// and when the microphone opens, and has `WalkingAudio` carry that out.
///
/// ## Background
/// The walk runs with the app in the background and the device locked: `WalkingAudio`
/// keeps the process alive, and the side channels are connections of their own, which
/// nothing in the app's background handling touches (`SessionManager` only tells the
/// terminal sessions that the app may be suspended; the app lock only covers the screen).
///
/// ## Privacy
/// What the agents say and what the user replies pass through here and are never written
/// anywhere. Held in memory for the walk: the utterances waiting to be spoken and each
/// agent's words of its turn (`WalkingCoordinator`, for "repeat"), the user's last message
/// with what became of it (for the screen), and the walk's log (`WalkingDiagnostics`), which
/// has what the user said and only the length of what agents said.
@MainActor
final class WalkingModel: ObservableObject {
    /// The chosen panes of one Zellij session on one host.
    struct Target {
        var profile: Profile
        var session: String
        /// The side channel; the start screen listed the panes over it.
        var host: SSHWalkingHost
        var panes: [Pane]
    }

    struct Pane {
        var pane: ZellijPane
        /// How the agent is called aloud; distinct within the walk.
        var name: String
    }

    struct AgentStatus: Identifiable, Equatable {
        let id: String
        let name: String
        var activity = WalkingActivity.idle
        /// The pane is gone.
        var isClosed = false
    }

    enum Now: Equatable {
        case waiting
        case speaking(String)
        case listening
    }

    @Published private(set) var agents: [AgentStatus]
    @Published private(set) var now = Now.waiting
    /// Why the audio or listening did not work (`WalkingAudio.problem`).
    @Published private(set) var problem: String?
    /// The names of the hosts whose side channel is down right now.
    @Published private(set) var lostHosts: [String] = []
    @Published private(set) var isEnded = false
    /// What was heard last and what became of it ("Sent to PM: …", "Nothing heard."), so
    /// that a message that went nowhere can be told from one that was never understood.
    @Published private(set) var lastExchange: String?

    private struct Route {
        let feed: WalkingFeed
        let pane: String
        let name: String
    }

    private let targets: [Target]
    private var coordinator: WalkingCoordinator
    private let audio = WalkingAudio()
    private var routes: [String: Route] = [:]
    private var pumps: [Task<Void, Never>] = []
    private var terminationObserver: (any NSObjectProtocol)?
    /// The microphone was last opened by the button, not after a read-out.
    private var askedByButton = false

    static func agentID(profileID: String, session: String, pane: String) -> String {
        "\(profileID)|\(session)|\(pane)"
    }

    /// - Parameter settings: `walking_read_back`, `walking_speech_rate` and `walking_voices` as they are when the
    ///   walk starts.
    init(targets: [Target], settings: AppSettings) {
        self.targets = targets
        var agents: [WalkingCoordinator.Agent] = []
        var voices: [String: String] = [:]
        for target in targets {
            for pane in target.panes {
                let id = Self.agentID(profileID: target.profile.id, session: target.session, pane: pane.pane.id)
                agents.append(WalkingCoordinator.Agent(id: id, name: pane.name))
                voices[id] = WalkingVoices.voice(
                    session: target.session, tab: pane.pane.tabName, in: settings.walkingVoices)
            }
        }
        var configuration = WalkingCoordinator.Configuration()
        configuration.readBack = settings.walkingReadBack
        coordinator = WalkingCoordinator(agents: agents, configuration: configuration)
        self.agents = agents.map { AgentStatus(id: $0.id, name: $0.name) }
        audio.voices = voices
        audio.speed = settings.walkingSpeechRate
        audio.talkOver = settings.walkingTalkOver
    }

    /// Takes the audio and starts following the panes. Throws when the audio session or
    /// its engine cannot be started; nothing runs then.
    func start() throws {
        guard pumps.isEmpty, !isEnded else { return }
        let log = WalkingDiagnostics.shared
        log.begin()
        for target in targets {
            let panes = target.panes.map { "\($0.name) = \($0.pane.id) (tab “\($0.pane.tabName)”)" }
            log.add("following · session “\(target.session)” · \(panes.joined(separator: ", "))")
        }
        audio.onLog = { text in log.add(text) }
        audio.onInput = { [weak self] input in self?.input(input) }
        audio.onChange = { [weak self] in self?.audioChanged() }
        try audio.start()
        // Again: only now is the route the walk's own (the line above is from before).
        log.addRoute()
        log.add("stop word · \(audio.talkOver.rawValue)")

        for target in targets {
            let feed = WalkingFeed(host: target.host, session: target.session, panes: target.panes.map(\.pane.id))
            let profileID = target.profile.id
            let session = target.session
            let hostName = target.profile.name
            for pane in target.panes {
                let id = Self.agentID(profileID: profileID, session: session, pane: pane.pane.id)
                routes[id] = Route(feed: feed, pane: pane.pane.id, name: pane.name)
            }
            pumps.append(
                Task { [weak self] in
                    for await event in feed.events() {
                        guard let self, !self.isEnded else { return }
                        self.handle(event, hostName: hostName) { pane in
                            Self.agentID(profileID: profileID, session: session, pane: pane)
                        }
                    }
                })
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    /// The button on screen (the headphone button arrives through `WalkingAudio`).
    func buttonPressed() {
        input(.button)
    }

    /// Ends the walk: the side channels are closed (which ends the followers on the
    /// hosts), the microphone and the audio session are given back, Now Playing is cleared.
    func end() {
        guard !isEnded else { return }
        isEnded = true
        WalkingDiagnostics.shared.add("walk ended")
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        terminationObserver = nil
        for pump in pumps { pump.cancel() }
        pumps = []
        routes = [:]
        audio.onChange = nil
        audio.stop()
        now = .waiting
        let hosts = targets.map(\.host)
        Task {
            for host in hosts { await host.close() }
        }
    }

    // MARK: Pump

    private func handle(_ event: WalkingFeed.Event, hostName: String, agentID: (String) -> String) {
        switch event {
        case .pane(let pane, let event):
            input(.pane(agent: agentID(pane), event))
        case .activity(let pane, let activity):
            let id = agentID(pane)
            if let index = agents.firstIndex(where: { $0.id == id }) {
                agents[index].activity = activity
                // A Claude Code was started in the pane again.
                agents[index].isClosed = false
            }
            input(.activity(agent: id, activity))
        case .paneClosed(let pane):
            let id = agentID(pane)
            guard let index = agents.firstIndex(where: { $0.id == id }), !agents[index].isClosed else { return }
            agents[index].isClosed = true
            agents[index].activity = .idle
            input(.notice("\(agents[index].name) has ended."))
        case .noAgent(let pane):
            let id = agentID(pane)
            guard let index = agents.firstIndex(where: { $0.id == id }), !agents[index].isClosed else { return }
            agents[index].isClosed = true
            input(.notice("There is no Claude Code in \(agents[index].name)."))
        case .unreachable:
            if !lostHosts.contains(hostName) { lostHosts.append(hostName) }
            input(.notice("\(hostName) cannot be reached."))
        case .interrupted:
            if !lostHosts.contains(hostName) { lostHosts.append(hostName) }
            input(.notice("Connection to \(hostName) lost."))
        case .resumed:
            lostHosts.removeAll { $0 == hostName }
            input(.notice("Connection to \(hostName) is back."))
        }
    }

    private func input(_ input: WalkingCoordinator.Input) {
        guard !isEnded else { return }
        WalkingDiagnostics.shared.add("in  · " + describe(input))
        var heard: String?
        if case .heard(let text) = input { heard = text }
        if case .button = input { askedByButton = true }
        // Silence after a read-out is the usual case, not a message that was missed.
        let silence = askedByButton ? "Nothing heard." : "No reply."
        if heard != nil { askedByButton = false }
        for output in coordinator.handle(input) {
            WalkingDiagnostics.shared.add("out · " + describe(output))
            if case .send(let agent, let text) = output {
                if let heard { lastExchange = "Sent to \(routes[agent]?.name ?? "?"): “\(heard)”" }
                send(text, to: agent)
            } else {
                if case .cue(.dropped) = output, let heard {
                    lastExchange = heard.isEmpty ? silence : "Not sent: “\(heard)”"
                }
                audio.perform(output)
            }
        }
    }

    private func send(_ text: String, to agent: String) {
        guard let route = routes[agent] else { return }
        Task { [weak self] in
            do {
                try await route.feed.send(text, to: route.pane)
                WalkingDiagnostics.shared.add("typed into \(route.name) (\(route.pane))")
            } catch {
                WalkingDiagnostics.shared.add("typing into \(route.name) (\(route.pane)) failed")
                // The reason is not spoken: it may quote the host.
                self?.input(.notice("The message to \(route.name) could not be sent."))
            }
        }
    }

    // MARK: Log

    private func name(_ agent: String?) -> String {
        guard let agent else { return "the app" }
        return routes[agent]?.name ?? agents.first { $0.id == agent }?.name ?? "?"
    }

    /// What the user said is written out; what an agent said is not, only how much.
    private func describe(_ input: WalkingCoordinator.Input) -> String {
        switch input {
        case .pane(let agent, .said(let text)): "\(name(agent)) said \(text.count) characters"
        case .pane(let agent, .waiting): "\(name(agent)) is waiting for the user"
        case .pane(let agent, .finished(let spoke)): "\(name(agent)) finished its turn (\(spoke ? "with" : "without") words)"
        case .activity(let agent, let activity): "\(name(agent)) is \(activity)"
        case .notice(let text): "notice: \(text)"
        case .speechFinished: "speech finished"
        case .heard(let text): text.isEmpty ? "heard nothing" : "heard “\(text)”"
        case .button: "button"
        case .stopWord: "the user said “stop” while the app spoke"
        }
    }

    private func describe(_ output: WalkingCoordinator.Output) -> String {
        switch output {
        case .speak(let text, let agent):
            agent == nil ? "speak “\(text)”" : "speak \(text.count) characters of \(name(agent))"
        case .stopSpeaking: "stop speaking"
        case .listen(let window): "open the microphone, \(window) s for the first word"
        case .stopListening: "close the microphone"
        case .send(let agent, _): "send to \(name(agent))"
        case .cue(let cue): "tone: \(cue)"
        }
    }

    private func audioChanged() {
        switch audio.activity {
        case .idle: now = .waiting
        case .speaking: now = .speaking(audio.spokenText ?? "")
        case .listening: now = .listening
        }
        problem = audio.problem
    }
}
#endif
