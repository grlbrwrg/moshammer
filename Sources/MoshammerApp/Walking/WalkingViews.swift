#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import MoshammerConfig
import SessionKit
import SwiftUI

/// "Walking mode" in a list (home screen, session drawer); only with `app.walking_mode`.
struct WalkingEntrySection: View {
    @ObservedObject var app: AppModel
    let action: () -> Void

    var body: some View {
        if app.configuration.app.walkingMode {
            Section {
                Button(action: action) {
                    Label {
                        HStack(spacing: 8) {
                            Text("Walking mode")
                            BetaBadge()
                        }
                    } icon: {
                        Image(systemName: "figure.walk")
                    }
                }
            } footer: {
                Text("Agents in your Zellij sessions are read aloud and answered by voice.")
            }
        }
    }
}

/// Puts the start screen, and then the walk, over the whole app.
struct WalkingCover: ViewModifier {
    @ObservedObject var app: AppModel
    @ObservedObject var presenter: WalkingPresenter

    func body(content: Content) -> some View {
        content.fullScreenCover(
            isPresented: Binding(get: { presenter.isPresented }, set: { if !$0 { presenter.endWalk() } })
        ) {
            Group {
                if let walk = presenter.walk {
                    WalkingView(walk: walk) { presenter.endWalk() }
                } else {
                    WalkingStartView(app: app, manager: app.sessions, presenter: presenter)
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Start screen

/// Before a walk (ADR 0023): the panes of the open sessions' Zellij sessions, which of
/// them are followed, what they are called and which voice reads them.
struct WalkingStartView: View {
    @ObservedObject var app: AppModel
    let presenter: WalkingPresenter
    @StateObject private var setup: WalkingSetup
    @StateObject private var readiness = WalkingReadiness()
    @State private var passwords: [String: String] = [:]
    @State private var startProblem: String?
    @State private var lastLogCopied = false
    @ObservedObject private var diagnostics = WalkingDiagnostics.shared
    private let voices = WalkingVoiceCatalog.english()

    init(app: AppModel, manager: SessionManager, presenter: WalkingPresenter) {
        self.app = app
        self.presenter = presenter
        _setup = StateObject(wrappedValue: WalkingSetup(manager: manager))
    }

    var body: some View {
        NavigationStack {
            List {
                readinessSection
                if setup.groups.isEmpty {
                    Section {
                        Text("Open a session that attaches to a Zellij session first (the grid symbol next to a host).")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach($setup.groups) { $group in
                    groupSection($group)
                }
                if !setup.skipped.isEmpty {
                    Section {
                        ForEach(Array(setup.skipped.enumerated()), id: \.offset) { _, name in
                            Text(name)
                        }
                    } header: {
                        Text("Not offered")
                    } footer: {
                        Text("The startup command of these sessions does not attach to a Zellij session by name.")
                    }
                }
                Section {
                    Button("Start") { start() }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .disabled(setup.chosenCount == 0 || readiness.state != .ready)
                } footer: {
                    if let startProblem {
                        Text(startProblem).foregroundStyle(Color.errorText)
                    } else {
                        Text(
                            "During a walk other audio stops and the headphone button opens the microphone. Say an agent's name first to talk to that one; “repeat”, “status” and “skip” are commands."
                        )
                    }
                }
                if !diagnostics.log.isEmpty {
                    Section {
                        Button(lastLogCopied ? "Log copied" : "Copy the last walk's log") {
                            diagnostics.copy()
                            lastLogCopied = true
                        }
                    } footer: {
                        Text(
                            "For troubleshooting: what happened on the last walk, with what was heard. It is kept in memory only, until the next walk starts or the app is closed."
                        )
                    }
                }
            }
            .navigationTitle("Walking mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        Text("Walking mode").font(.headline)
                        BetaBadge()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                }
            }
        }
        .task {
            readiness.check()
            await setup.loadAll()
        }
    }

    // MARK: Microphone and speech model

    @ViewBuilder private var readinessSection: some View {
        switch readiness.state {
        case .ready:
            EmptyView()
        case .checking:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking the microphone and the speech model…").foregroundStyle(.secondary)
                }
            }
        case .microphoneDenied:
            Section {
                Label(
                    "Moshammer needs the microphone for walking mode. Allow it in Settings › Moshammer › Microphone.",
                    systemImage: "mic.slash")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button("Check again") { readiness.check() }
            }
        case .needsDownload:
            Section {
                Text("Walking mode needs the English speech model, so that speech is recognised on this iPhone.")
                Button("Download the English speech model") { readiness.download() }
            } footer: {
                Text("iOS downloads it from Apple. Nothing you say is sent anywhere.")
            }
        case .downloading(let fraction):
            Section {
                ProgressView(value: fraction) {
                    Text("Downloading the English speech model…")
                }
            }
        case .unavailable(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
                Button("Check again") { readiness.check() }
            }
        }
    }

    // MARK: Sessions and panes

    @ViewBuilder private func groupSection(_ group: Binding<WalkingSetup.Group>) -> some View {
        let value = group.wrappedValue
        Section {
            switch value.state {
            case .loading:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Asking \(value.profile.host)…").foregroundStyle(.secondary)
                }
            case .listed:
                ForEach(group.rows) { $row in
                    paneRow($row, session: value.session)
                }
            case .passwordNeeded:
                let typed = Binding(
                    get: { passwords[value.id] ?? "" }, set: { passwords[value.id] = $0 })
                SecureField("Password for \(value.profile.user)@\(value.profile.host)", text: typed)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { signIn(value.id) }
                Button("Sign in") { signIn(value.id) }
                    .disabled(typed.wrappedValue.isEmpty)
            case .unavailable(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                Button("Try again") { Task { await setup.load(value.id) } }
            }
        } header: {
            Text("\(value.profile.name) · \(value.session)")
        } footer: {
            if value.state == .passwordNeeded {
                Text("Used for walking mode's own connection and kept in memory until the app ends. Not saved.")
            }
        }
    }

    private func signIn(_ id: String) {
        let typed = passwords[id] ?? ""
        passwords[id] = nil
        guard !typed.isEmpty else { return }
        Task { await setup.load(id, password: typed) }
    }

    private func paneRow(_ row: Binding<WalkingSetup.Row>, session: String) -> some View {
        let pane = row.wrappedValue.pane
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                row.wrappedValue.isChosen.toggle()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: row.wrappedValue.isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(row.wrappedValue.isChosen ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pane.tabName.isEmpty ? "Tab" : pane.tabName)
                        Text(pane.title.isEmpty ? pane.id : pane.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(pane.tabName), \(pane.title)")
            .accessibilityValue(row.wrappedValue.isChosen ? "Chosen" : "Not chosen")

            if row.wrappedValue.isChosen {
                LabeledContent("Spoken name") {
                    TextField(
                        "Name",
                        text: Binding(
                            get: { row.wrappedValue.name },
                            set: {
                                row.wrappedValue.name = $0
                                row.wrappedValue.nameEdited = true
                            })
                    )
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                }
                HStack {
                    Picker("Voice", selection: voice(session: session, tab: pane.tabName)) {
                        Text(sessionVoice(session) == nil ? "Default" : "Default (the session's voice)").tag("")
                        ForEach(voices, id: \.identifier) { voice in
                            Text(WalkingVoiceCatalog.label(voice)).tag(voice.identifier)
                        }
                        // A voice chosen earlier that is not on the device any more.
                        if let missing = missingVoice(session: session, tab: pane.tabName) {
                            Text("Not installed (Default is used)").tag(missing)
                        }
                    }
                    Button {
                        setup.playSample(
                            name: row.wrappedValue.name,
                            voiceIdentifier: WalkingVoices.voice(
                                session: session, tab: pane.tabName, in: app.configuration.app.walkingVoices))
                    } label: {
                        Label("Play a sample", systemImage: "play.circle")
                            .labelStyle(.iconOnly)
                            .font(.title3)
                            .frame(width: 44, height: 36)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Voices (`app.walking_voices`)

    /// The tab's voice in the config; "" = none (the default voice). Panes of one tab share
    /// the entry. Saved at once, the way the settings screen saves.
    private func voice(session: String, tab: String) -> Binding<String> {
        let key = WalkingVoices.key(session: session, tab: tab)
        return Binding(
            get: { app.configuration.app.walkingVoices[key] ?? "" },
            set: { identifier in
                var new = app.configuration
                if identifier.isEmpty {
                    new.app.walkingVoices.removeValue(forKey: key)
                } else {
                    new.app.walkingVoices[key] = identifier
                }
                app.apply(new)
            })
    }

    /// A voice for the whole session, written into the file by hand.
    private func sessionVoice(_ session: String) -> String? {
        guard let voice = app.configuration.app.walkingVoices[session], !voice.isEmpty else { return nil }
        return voice
    }

    private func missingVoice(session: String, tab: String) -> String? {
        let key = WalkingVoices.key(session: session, tab: tab)
        guard let identifier = app.configuration.app.walkingVoices[key], !identifier.isEmpty,
            !voices.contains(where: { $0.identifier == identifier })
        else { return nil }
        return identifier
    }

    // MARK: Start and cancel

    private func start() {
        setup.stopSample()
        let targets = setup.targets()
        guard !targets.isEmpty else { return }
        let walk = WalkingModel(targets: targets, settings: app.configuration.app)
        do {
            try walk.start()
        } catch {
            let ns = error as NSError
            startProblem = "The audio could not be started. \(ns.localizedDescription) (\(ns.domain) \(ns.code))"
            return
        }
        readiness.cancel()
        setup.closeHosts(except: targets)
        presenter.began(walk)
    }

    private func cancel() {
        setup.stopSample()
        readiness.cancel()
        setup.closeHosts()
        presenter.endWalk()
    }
}

// MARK: - The walk

/// The screen of a walk: made to be read at a glance and hit without looking. The screen
/// dims and locks as usual; the walk goes on.
struct WalkingView: View {
    @ObservedObject var walk: WalkingModel
    let onEnd: () -> Void
    @State private var confirmEnd = false
    @State private var logCopied = false

    var body: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(walk.agents) { agent in
                    HStack(alignment: .firstTextBaseline) {
                        Text(agent.name)
                            .font(.title2.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 12)
                        Text(Self.label(agent))
                            .font(.title3)
                            .foregroundStyle(Self.color(agent))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !walk.lostHosts.isEmpty {
                Label("No connection to \(walk.lostHosts.joined(separator: ", ")). Trying again…", systemImage: "wifi.slash")
                    .font(.callout)
                    .foregroundStyle(Color.warningText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let exchange = walk.lastExchange {
                Text(exchange)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = walk.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Color.errorText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(spacing: 6) {
                Text(nowTitle)
                    .font(.system(size: 44, weight: .bold))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                if case .speaking(let text) = walk.now {
                    Text(text)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.top, 8)

            Button {
                walk.buttonPressed()
            } label: {
                VStack(spacing: 12) {
                    Image(systemName: buttonSymbol)
                        .font(.system(size: 72, weight: .semibold))
                    Text(buttonTitle)
                        .font(.system(size: 34, weight: .bold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.white)
                .background(buttonColor, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityHint("The same as the headphone button")

            HStack {
                Button(logCopied ? "Log copied" : "Copy log") {
                    WalkingDiagnostics.shared.copy()
                    logCopied = true
                }
                .font(.callout)
                .accessibilityHint("Copies what happened on this walk, with what was heard, for troubleshooting")
                Spacer()
                Button("End walk", role: .destructive) { confirmEnd = true }
                    .font(.title3.weight(.semibold))
            }
            .padding(.vertical, 8)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .confirmationDialog("End the walk?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End walk", role: .destructive) { onEnd() }
            Button("Keep walking", role: .cancel) {}
        }
    }

    private var nowTitle: String {
        switch walk.now {
        case .waiting: "Waiting"
        case .speaking: "Speaking"
        case .listening: "Listening…"
        }
    }

    private var buttonTitle: String {
        switch walk.now {
        case .waiting: "Talk"
        case .speaking: "Skip"
        case .listening: "Done"
        }
    }

    private var buttonSymbol: String {
        switch walk.now {
        case .waiting: "mic.fill"
        case .speaking: "forward.fill"
        case .listening: "checkmark"
        }
    }

    private var buttonColor: Color {
        switch walk.now {
        case .waiting: .blue
        case .speaking: .indigo
        case .listening: .red
        }
    }

    private static func label(_ agent: WalkingModel.AgentStatus) -> String {
        if agent.isClosed { return "Closed" }
        switch agent.activity {
        case .working: return "Working"
        case .askingPermission: return "Needs permission"
        case .idle: return "Idle"
        }
    }

    private static func color(_ agent: WalkingModel.AgentStatus) -> Color {
        if agent.isClosed { return .secondary }
        switch agent.activity {
        case .working: return .green
        case .askingPermission: return Color.warningText
        case .idle: return .secondary
        }
    }
}
#endif
