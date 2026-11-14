#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import MoshammerConfig
import SessionKit
import SwiftUI
import Transport

/// Whether a walk is being set up or is on; owned by `AppModel`, shown by `WalkingCover`.
@MainActor
final class WalkingPresenter: ObservableObject {
    /// The start screen is up.
    @Published var startShown = false
    /// The walk that is on.
    @Published private(set) var walk: WalkingModel?
    /// "Walking mode" was chosen in the session drawer: the start screen comes up once
    /// that sheet is gone.
    var startPending = false

    var isPresented: Bool { startShown || walk != nil }

    func showPendingStart() {
        guard startPending else { return }
        startPending = false
        startShown = true
    }

    func began(_ walk: WalkingModel) {
        self.walk = walk
        startShown = false
    }

    func endWalk() {
        walk?.end()
        walk = nil
        startShown = false
    }
}

/// What a walk needs from the device before it can start (ADR 0023): the microphone
/// permission and the English on-device speech model. Uses the dictation's
/// `VoiceRecognizer` for both, so the checks and the download are the same.
@MainActor
final class WalkingReadiness: ObservableObject {
    enum State: Equatable {
        case checking
        case ready
        case microphoneDenied
        /// The English model is supported but not installed.
        case needsDownload
        case downloading(Double)
        case unavailable(String)
    }

    @Published private(set) var state = State.checking
    private let recognizer = VoiceRecognizer()

    init() {
        recognizer.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// Asks for the microphone (the system's prompt, the first time), then looks for the model.
    func check() {
        state = .checking
        recognizer.requestPermission()
    }

    /// The user agreed to the download; iOS fetches the model from Apple.
    func download() {
        state = .downloading(0)
        recognizer.startDownload(.en)
    }

    func cancel() {
        recognizer.abort()
    }

    private func handle(_ event: VoiceEvent) {
        switch event {
        case .permission(.granted):
            recognizer.prepare(.en)
        case .permission:
            state = .microphoneDenied
        case .assets(let status, _):
            switch status {
            case .installed: state = .ready
            case .needsDownload: state = .needsDownload
            case .unsupportedLanguage:
                state = .unavailable("iOS has no on-device speech model for English on this iPhone.")
            case .unavailableOnDevice:
                state = .unavailable("On-device speech recognition is not available on this iPhone.")
            case .failed(let detail):
                state = .unavailable("The speech model could not be checked. \(detail)")
            }
        case .downloadProgress(let fraction):
            state = .downloading(fraction)
        case .downloadFinished:
            recognizer.prepare(.en)
        case .downloadFailed(let detail):
            state = .unavailable("The speech model was not installed. \(detail)")
        default:
            break
        }
    }
}

/// The start screen's state: the Zellij sessions of the open sessions, their panes, which
/// are chosen and what they are called.
@MainActor
final class WalkingSetup: ObservableObject {
    struct Row: Identifiable {
        let pane: ZellijPane
        var isChosen: Bool
        var name: String
        /// The user typed a name: it is not replaced by a proposal any more.
        var nameEdited = false
        var id: String { pane.id }
    }

    enum State: Equatable {
        case loading
        case listed
        case passwordNeeded
        /// Why this session is not offered.
        case unavailable(String)
    }

    /// One Zellij session on one host.
    struct Group: Identifiable {
        let id: String
        let profile: Profile
        let session: String
        var state = State.loading
        var rows: [Row] = []
        /// The side channel the panes were listed over; the walk goes on with it.
        var host: SSHWalkingHost?
    }

    @Published var groups: [Group] = []
    /// Open sessions without a Zellij session to look into, by their display name.
    @Published private(set) var skipped: [String] = []

    private let manager: SessionManager
    private let sampler = AVSpeechSynthesizer()

    init(manager: SessionManager) {
        self.manager = manager
        // The sample is played before a walk has an audio session: the system's own.
        sampler.usesApplicationAudioSession = false
        for session in manager.sessions {
            let profile = session.resolved.profile
            guard let command = session.plan.startupCommand?.command,
                let name = ZellijSessions.sessionName(inStartupCommand: command)
            else {
                skipped.append(session.displayName)
                continue
            }
            let id = "\(profile.id)|\(name)"
            if !groups.contains(where: { $0.id == id }) {
                groups.append(Group(id: id, profile: profile, session: name))
            }
        }
    }

    var chosenCount: Int {
        groups.reduce(0) { $0 + $1.rows.filter(\.isChosen).count }
    }

    func loadAll() async {
        await withTaskGroup(of: Void.self) { tasks in
            for id in groups.map(\.id) {
                tasks.addTask { await self.load(id) }
            }
        }
    }

    /// Lists the panes of one session. `typed`: a password the user just entered.
    func load(_ id: String, password typed: String? = nil) async {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        let group = groups[index]
        groups[index].state = .loading
        groups[index].rows = []
        groups[index].host = nil
        if let old = group.host { await old.close() }

        let access: SessionManager.ExecAccess
        switch await manager.execAccess(for: group.profile, password: typed) {
        case .success(let value): access = value
        case .failure(let error):
            finish(id, failure: error)
            return
        }
        // Keepalive stays on (the config's default): this connection lasts the whole walk.
        let host = SSHWalkingHost {
            try await SSHConnection.connect(access.config, hostKeyVerifier: access.verifier)
        }
        do {
            let result = try await host.run(ZellijPaneCommands.list(session: group.session))
            manager.execSucceeded(access)
            let listing = ZellijPaneCommands.parseList(
                stdout: result.stdout, stderr: result.stderrText, exitStatus: result.exitStatus)
            guard case .panes(let panes) = listing, !panes.isEmpty else {
                await host.close()
                finish(id, state: .unavailable(Self.reason(listing, group: group)))
                return
            }
            // Only a pane with a Claude Code in it can be followed: what the agent says is
            // read from Claude Code's own files (`ClaudeSessionCommands`).
            let found = try await host.run(ClaudeSessionCommands.discover(session: group.session))
            let agents = ClaudeSessionCommands.parseDiscover(stdout: found.stdout)
            let followable = panes.filter { agents.contains($0.id) }
            guard !followable.isEmpty else {
                await host.close()
                finish(
                    id,
                    state: .unavailable(
                        "No Claude Code is running in the Zellij session “\(group.session)” on \(group.profile.host). "
                            + "Walking mode reads what Claude Code says."))
                return
            }
            guard let index = groups.firstIndex(where: { $0.id == id }) else {
                await host.close()
                return
            }
            groups[index].host = host
            groups[index].rows = followable.map { Row(pane: $0, isChosen: false, name: "") }
            groups[index].state = .listed
            proposeNames()
        } catch {
            await host.close()
            finish(id, failure: manager.execFailure(error, access: access, fallback: "The panes could not be listed."))
        }
    }

    private func finish(_ id: String, failure: SessionManager.ZellijListError) {
        switch failure {
        case .passwordNeeded: finish(id, state: .passwordNeeded)
        case .message(let message): finish(id, state: .unavailable(message))
        }
    }

    private func finish(_ id: String, state: State) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].state = state
    }

    private static func reason(_ listing: ZellijPaneListing, group: Group) -> String {
        switch listing {
        case .panes: "The Zellij session “\(group.session)” has no terminal panes."
        case .zellijMissing:
            "zellij was not found on \(group.profile.host). It has to be on the PATH of your login shell."
        case .zellijTooOld: "Walking mode needs Zellij 0.44 or newer on \(group.profile.host)."
        case .noSuchSession: "The Zellij session “\(group.session)” does not exist on \(group.profile.host) (any more)."
        case .failed(let message): message
        }
    }

    /// Proposes names for all listed panes together, so that they are distinct across
    /// sessions; names the user typed stay.
    private func proposeNames() {
        let panes = groups.flatMap { $0.rows.map(\.pane) }
        var proposals = WalkingNames.defaults(for: panes)[...]
        for g in groups.indices {
            for r in groups[g].rows.indices {
                let proposal = proposals.removeFirst()
                if !groups[g].rows[r].nameEdited { groups[g].rows[r].name = proposal }
            }
        }
    }

    /// The chosen panes as the walk's targets, with distinct names.
    func targets() -> [WalkingModel.Target] {
        let chosen = groups.flatMap { group in group.rows.filter(\.isChosen).map { (group.id, $0) } }
        var names = WalkingNames.unique(chosen.map(\.1.name))[...]
        return groups.compactMap { group in
            let rows = group.rows.filter(\.isChosen)
            let panes = rows.map { WalkingModel.Pane(pane: $0.pane, name: names.removeFirst()) }
            guard let host = group.host, !panes.isEmpty else { return nil }
            return WalkingModel.Target(profile: group.profile, session: group.session, host: host, panes: panes)
        }
    }

    /// Closes the side channels a walk does not use: all of them when the start screen is
    /// left without a walk.
    func closeHosts(except targets: [WalkingModel.Target] = []) {
        let used = Set(targets.map { ObjectIdentifier($0.host) })
        let unused = groups.compactMap(\.host).filter { !used.contains(ObjectIdentifier($0)) }
        Task {
            for host in unused { await host.close() }
        }
    }

    /// Says "This is <name>." in the voice the pane's tab would be read with.
    func playSample(name: String, voiceIdentifier: String?) {
        sampler.stopSpeaking(at: .immediate)
        let spoken = WalkingNames.unique([name])[0]
        let utterance = AVSpeechUtterance(string: "This is \(spoken).")
        utterance.voice = WalkingVoiceCatalog.voice(identifier: voiceIdentifier) ?? WalkingVoiceCatalog.defaultVoice()
        sampler.speak(utterance)
    }

    func stopSample() {
        sampler.stopSpeaking(at: .immediate)
    }
}
#endif
