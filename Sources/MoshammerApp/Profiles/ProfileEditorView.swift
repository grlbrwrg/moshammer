#if canImport(UIKit)
import KeyStore
import MoshammerConfig
import SessionKit
import SwiftUI

/// Creates or edits one host profile. Save validates the whole config with the same rules as
/// the file loader and writes `config.toml`.
///
/// The id is chosen when the profile is created and fixed afterwards: saved passwords and
/// `app.default_profile` refer to it, and it is the default Zellij session name.
struct ProfileEditorView: View {
    @ObservedObject var app: AppModel
    /// `nil` = a new profile.
    let profileID: String?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = Profile(id: "", name: "", host: "", user: "")
    @State private var portText = "22"
    @State private var loaded = false
    /// New profile: the id follows the name until the id field is edited.
    @State private var idFollowsName = true
    /// The startup command follows the id while it is the default.
    @State private var startupFollowsID = true
    @State private var issues: [ConfigIssue] = []
    @State private var hasSavedPassword = false
    @State private var missing = false
    @State private var scrollKey: ScrollKey?

    private var isNew: Bool { profileID == nil }

    var body: some View {
        Form {
            if missing {
                Text("This profile no longer exists.")
            } else {
                hostSection
                signInSection
                moshSection
                startupSection
                scrollSection
                appearanceSection
                clipboardSection
                voiceSection
                otherIssuesSection
            }
        }
        .navigationTitle(isNew ? "New host" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(missing)
            }
        }
        .onAppear { load() }
        .sheet(item: $scrollKey) { key in
            ActionSheet(
                title: key == .up ? "Scrolling up sends" : "Scrolling down sends",
                action: key == .up ? draft.scroll.up : draft.scroll.down,
                zellijNames: app.configuration.zellijActions.keys.sorted()
            ) { action in
                if key == .up { draft.scroll.up = action } else { draft.scroll.down = action }
            }
        }
    }

    // MARK: Sections

    private var hostSection: some View {
        Section {
            TextField("Name", text: $draft.name)
                .onChange(of: draft.name) { nameChanged() }
            TextField("Host name or address", text: $draft.host)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            errors("host")
            TextField("Port", text: $portText)
                .keyboardType(.numberPad)
            errors("port")
            TextField("User", text: $draft.user)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            errors("user")
            if isNew {
                TextField("Id", text: $draft.id)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .onChange(of: draft.id) { idChanged() }
            } else {
                LabeledContent("Id") {
                    Text(draft.id).font(.body.monospaced())
                }
            }
            errors("id")
        } header: {
            Text("Host")
        } footer: {
            Text(
                isNew
                    ? "The id names this profile in config.toml and is the default Zellij session name. Letters, digits, - and _ only; it cannot be changed later."
                    : "The id cannot be changed.")
        }
    }

    private var signInSection: some View {
        Section {
            Picker("Transport", selection: $draft.transport) {
                Text("SSH").tag(TransportKind.ssh)
                Text("Mosh").tag(TransportKind.mosh)
            }
            Picker("Sign in with", selection: $draft.sshKey) {
                Text("Password").tag(String?.none)
                ForEach(app.keys) { key in
                    Text(key.name).tag(String?.some(key.id.rawValue))
                }
                if let id = draft.sshKey, app.key(id: id) == nil {
                    Text("Missing key").tag(String?.some(id))
                }
            }
            errors("ssh_key")
            if hasSavedPassword {
                Button("Forget saved password", role: .destructive) {
                    let (passwords, id) = (app.passwords, draft.id)
                    Task {
                        try? await passwords.delete(forProfileID: id)
                        hasSavedPassword = await passwords.hasPassword(forProfileID: id)
                    }
                }
            }
        } header: {
            Text("Connection")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if draft.transport == .mosh {
                    Text(
                        "Mosh signs in over SSH, starts mosh-server there and then talks UDP. The session survives network changes and the app being suspended. If UDP does not get through, the session uses SSH and says so."
                    )
                }
                if draft.sshKey == nil {
                    Text(
                        hasSavedPassword
                            ? "A password for this profile is saved in the Keychain."
                            : "The app asks for the password when connecting. It is stored only if you choose “Save in Keychain” there."
                    )
                } else {
                    Text(
                        "If the server does not accept the key and allows passwords, the app asks for the password instead."
                    )
                }
            }
        }
    }

    // MARK: Mosh (`[profiles.mosh]`, ADR 0011)

    @ViewBuilder private var moshSection: some View {
        if draft.transport == .mosh {
            Section {
                TextField(
                    "mosh-server",
                    text: Binding(
                        get: { draft.mosh.serverCommand ?? "" },
                        set: { draft.mosh.serverCommand = $0.isEmpty ? nil : $0 })
                )
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                Toggle(
                    "Fixed UDP port range",
                    isOn: Binding(
                        get: { draft.mosh.udpPortRange != nil },
                        set: { draft.mosh.udpPortRange = $0 ? UDPPortRange(60001, 60010) : nil }))
                if let range = draft.mosh.udpPortRange {
                    LabeledContent("First port") {
                        TextField(
                            "60001",
                            value: Binding(get: { range.first }, set: { draft.mosh.udpPortRange?.first = $0 }),
                            format: .number.grouping(.never)
                        )
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Last port") {
                        TextField(
                            "60010",
                            value: Binding(get: { range.last }, set: { draft.mosh.udpPortRange?.last = $0 }),
                            format: .number.grouping(.never)
                        )
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                    }
                }
                Picker("Local echo", selection: $draft.moshPrediction) {
                    Text("On slow connections").tag(MoshPredictionMode.adaptive)
                    Text("Always").tag(MoshPredictionMode.always)
                    Text("Never").tag(MoshPredictionMode.never)
                }
                errors("mosh.prediction")
                LabeledContent("Locale") {
                    TextField(MoshSettings.defaultLocale, text: $draft.mosh.locale)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Mosh")
            } footer: {
                Text(
                    "Server command: the program to start on the host, when it is not “mosh-server” on the PATH. Port range: set it when only some UDP ports reach the host (the docker test server forwards 61001–61011); otherwise mosh-server picks one from 60001 on. Locale: a UTF-8 locale that exists on the host; C.UTF-8 and en_US.UTF-8 are tried as well. Local echo: typed characters appear at once instead of after the round trip to the host, underlined on slower connections until the host confirms them; nothing is shown where the host does not echo (passwords). It applies to open sessions at once."
                )
            }
        }
    }

    private var startupSection: some View {
        Section {
            TextField("Plain shell", text: $draft.startupCommand, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
                .onChange(of: draft.startupCommand) {
                    startupFollowsID = draft.startupCommand == Profile.defaultStartupCommand(id: draft.id)
                }
            if draft.startupCommand != Profile.defaultStartupCommand(id: draft.id) {
                Button("Use default (\(Profile.defaultStartupCommand(id: draft.id)))") {
                    draft.startupCommand = Profile.defaultStartupCommand(id: draft.id)
                }
            }
            if !draft.startupCommand.isEmpty {
                Button("Clear (plain shell)") { draft.startupCommand = "" }
            }
        } header: {
            Text("Startup command")
        } footer: {
            Text(
                "Runs after login in your login shell; the session ends when it ends. The default attaches to the Zellij session named after the id, creating it if needed. Empty = plain shell."
            )
        }
    }

    /// The scroll key being edited in the action sheet.
    private enum ScrollKey: String, Identifiable {
        case up, down
        var id: String { rawValue }
    }

    private func applyScrollPreset(_ settings: ScrollSettings) {
        draft.scroll.mode = settings.mode
        draft.scroll.up = settings.up
        draft.scroll.down = settings.down
        draft.scroll.pixelsPerStep = settings.pixelsPerStep
    }

    /// A stepper binding that keeps the value on its grid (0.1 steps add up to 1.2000000000000002).
    private func rounded(_ keyPath: WritableKeyPath<ScrollSettings, Double>, digits: Double) -> Binding<Double> {
        Binding(
            get: { draft.scroll[keyPath: keyPath] },
            set: { draft.scroll[keyPath: keyPath] = ($0 * digits).rounded() / digits })
    }

    private var scrollSection: some View {
        Section {
            Picker("Scroll with", selection: $draft.scroll.mode) {
                Text("Mouse wheel events").tag(ScrollMode.wheel)
                Text("Keys").tag(ScrollMode.keys)
                Text("Local scrollback").tag(ScrollMode.scrollback)
            }
            Menu {
                ForEach(Presets.scrollPresets, id: \.id) { preset in
                    Button(preset.name) { applyScrollPreset(preset.settings) }
                }
            } label: {
                Label("Apply preset…", systemImage: "wand.and.stars")
            }
            if draft.scroll.mode == .keys {
                Button {
                    scrollKey = .up
                } label: {
                    ActionSummaryRow(title: "Scrolling up sends", action: draft.scroll.up)
                }
                .buttonStyle(.plain)
                Button {
                    scrollKey = .down
                } label: {
                    ActionSummaryRow(title: "Scrolling down sends", action: draft.scroll.down)
                }
                .buttonStyle(.plain)
            }
            Stepper(value: rounded(\.pixelsPerStep, digits: 1), in: 4...200, step: 2) {
                LabeledContent("Finger travel per step", value: "\(draft.scroll.pixelsPerStep.formatted()) pt")
            }
            Stepper(value: rounded(\.acceleration, digits: 10), in: 0.5...5, step: 0.1) {
                LabeledContent("Acceleration", value: "× \(draft.scroll.acceleration.formatted())")
            }
            errors(prefix: "scroll")
        } header: {
            Text("Scrolling")
        } footer: {
            Text(
                "One fixed mode per host. Mouse wheel is right for Zellij. Keys sends an action per step (arrows, Page Up/Down, …). Local scrollback works over SSH only. A smaller finger travel scrolls faster; acceleration above 1 makes fast flicks go further."
            )
        }
    }

    private var appearanceSection: some View {
        Section {
            Picker("Key bar", selection: $draft.keyBar) {
                ForEach(app.configuration.keyBars) { Text($0.name).tag($0.id) }
                if app.configuration.keyBar(id: draft.keyBar) == nil { Text(draft.keyBar).tag(draft.keyBar) }
            }
            errors("keybar")
            if let bar = app.configuration.keyBar(id: draft.keyBar) {
                NavigationLink("Edit “\(bar.name)”…", value: HomeRoute.appearance(.keyBar(bar.id)))
            }
            Picker("Gestures", selection: $draft.gestures) {
                ForEach(app.configuration.gestureMaps) { Text($0.name).tag($0.id) }
                if app.configuration.gestureMap(id: draft.gestures) == nil { Text(draft.gestures).tag(draft.gestures) }
            }
            errors("gestures")
            if let map = app.configuration.gestureMap(id: draft.gestures) {
                NavigationLink("Edit “\(map.name)”…", value: HomeRoute.appearance(.gestureMap(map.id)))
            }
            Picker("Theme", selection: $draft.theme) {
                ForEach(app.configuration.themes) { Text($0.name).tag($0.id) }
                if app.configuration.theme(id: draft.theme) == nil { Text(draft.theme).tag(draft.theme) }
            }
            errors("theme")
            if let theme = app.configuration.theme(id: draft.theme) {
                NavigationLink("Edit “\(theme.name)”…", value: HomeRoute.appearance(.theme(theme.id)))
            }
            // The terminal's ⋯ menu (ADR 0018). No choice = the menu with the id "default",
            // or the built-in one.
            Picker("Menu", selection: $draft.menu) {
                Text(app.configuration.menu(id: Presets.defaultMenuID).map { "Default (“\($0.name)”)" } ?? "Default (built-in)")
                    .tag(String?.none)
                ForEach(app.configuration.menus) { Text($0.name).tag(String?.some($0.id)) }
                if let id = draft.menu, app.configuration.menu(id: id) == nil { Text(id).tag(String?.some(id)) }
            }
            errors("menu")
            if let menu = app.configuration.menu(id: draft.menu ?? Presets.defaultMenuID) {
                NavigationLink("Edit “\(menu.name)”…", value: HomeRoute.appearance(.menu(menu.id)))
            } else {
                NavigationLink("Menus…", value: HomeRoute.appearance(.list(.menu)))
            }
        } header: {
            Text("Key bar, gestures, theme, menu")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("These are shared: editing one changes it for every host that uses it. More under Settings.")
                // A new host has the Zellij key bar and gestures; say so when it starts no Zellij.
                if let hint = app.configuration.plainShellHint(for: draft) {
                    Text(hint).foregroundStyle(Color.warningText)
                }
            }
        }
    }

    private var clipboardSection: some View {
        Section {
            Picker("Remote copy (OSC 52)", selection: $draft.clipboardOSC52) {
                Text("Allow").tag(ClipboardPolicy.allow)
                Text("Ask").tag(ClipboardPolicy.ask)
                Text("Deny").tag(ClipboardPolicy.deny)
            }
            Toggle("Confirm multi-line paste", isOn: $draft.pasteConfirmMultiline)
        } header: {
            Text("Clipboard")
        } footer: {
            Text("Whether programs on the server may set the iPhone clipboard. They can never read it.")
        }
    }

    private var voiceSection: some View {
        Section {
            Picker("Language", selection: $draft.voice.language) {
                Text("English").tag(VoiceLanguage.en)
                Text("Deutsch").tag(VoiceLanguage.de)
            }
            Picker("Mic key", selection: $draft.voice.activation) {
                Text("Tap to start and stop").tag(VoiceActivation.toggle)
                Text("Hold to talk").tag(VoiceActivation.pushToTalk)
            }
            Picker("After dictation", selection: $draft.voice.mode) {
                Text("Send").tag(VoiceMode.autoSend)
                Text("Send with Enter").tag(VoiceMode.autoSendEnter)
                Text("Review before sending").tag(VoiceMode.review)
            }
        } header: {
            Text("Voice input")
        } footer: {
            Text(voiceFooter)
        }
    }

    private var voiceFooter: String {
        let after =
            switch draft.voice.mode {
            case .autoSend: "the text is typed at the prompt, without Enter"
            case .autoSendEnter: "the text is typed and Enter is pressed"
            case .review: "the text is shown for editing first"
            }
        switch draft.voice.activation {
        case .toggle: return "Tap the mic key, speak, tap it again: \(after)."
        case .pushToTalk:
            return "Hold the mic key while speaking and let go: \(after). Slide the finger away from the key before letting go to discard."
        }
    }

    /// Errors that belong to no field above (Mosh settings from the file, other entries).
    @ViewBuilder private var otherIssuesSection: some View {
        let shown = ["host", "port", "user", "id", "ssh_key", "keybar", "gestures", "theme", "mosh.prediction"]
        let rest = issues.filter { issue in
            guard let field = field(of: issue) else { return true }
            return !shown.contains(field) && !field.hasPrefix("scroll")
        }
        if !rest.isEmpty {
            Section("Problems") {
                ForEach(Array(rest.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            }
        }
    }

    // MARK: Validation display

    private var profilePath: String {
        let index = app.configuration.profiles.firstIndex { $0.id == profileID } ?? app.configuration.profiles.count
        return "profiles[\(index)]"
    }

    /// The part of an issue's path below this profile, or `nil` for issues elsewhere.
    private func field(of issue: ConfigIssue) -> String? {
        let prefix = profilePath + "."
        guard issue.path.hasPrefix(prefix) else { return nil }
        return String(issue.path.dropFirst(prefix.count))
    }

    @ViewBuilder private func errors(_ name: String) -> some View {
        ForEach(issues.filter { field(of: $0) == name }.map(\.message), id: \.self) { message in
            Text(message)
                .font(.footnote)
                .foregroundStyle(Color.errorText)
        }
    }

    @ViewBuilder private func errors(prefix: String) -> some View {
        let matching = issues.filter { field(of: $0)?.hasPrefix(prefix) == true }
        ForEach(Array(matching.enumerated()), id: \.offset) { _, issue in
            Text("\(field(of: issue) ?? ""): \(issue.message)")
                .font(.footnote)
                .foregroundStyle(Color.errorText)
        }
    }

    // MARK: Editing

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let profileID {
            guard let profile = app.configuration.profile(id: profileID) else {
                missing = true
                return
            }
            draft = profile
            idFollowsName = false
            let (passwords, id) = (app.passwords, profile.id)
            Task { hasSavedPassword = await passwords.hasPassword(forProfileID: id) }
        } else {
            let id = ProfileNaming.uniqueID("host", existing: app.configuration.profiles.map(\.id))
            // What [new_hosts] says (ADR 0029): the setup of the first launch or Settings › New hosts.
            draft = app.configuration.newProfile(id: id, sshKey: app.keys.first?.id.rawValue)
        }
        portText = String(draft.port)
        startupFollowsID = draft.startupCommand == Profile.defaultStartupCommand(id: draft.id)
    }

    private func nameChanged() {
        guard isNew, idFollowsName else { return }
        let id = ProfileNaming.uniqueID(
            ProfileNaming.slug(draft.name), existing: app.configuration.profiles.map(\.id))
        if draft.id != id { draft.id = id }
    }

    private func idChanged() {
        if isNew, draft.id != ProfileNaming.uniqueID(
            ProfileNaming.slug(draft.name), existing: app.configuration.profiles.map(\.id))
        {
            idFollowsName = false
        }
        if startupFollowsID {
            draft.startupCommand = Profile.defaultStartupCommand(id: draft.id)
        }
    }

    private func save() {
        var profile = draft
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.id = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.name.isEmpty { profile.name = profile.host.isEmpty ? profile.id : profile.host }
        // An unusable port becomes 0, which the validation reports.
        profile.port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 0

        var new = app.configuration
        if let profileID, let index = new.profiles.firstIndex(where: { $0.id == profileID }) {
            new.profiles[index] = profile
        } else {
            new.profiles.append(profile)
        }

        // Problems of other hosts (a key missing from this iPhone) are theirs to fix: only
        // this host's errors and new ones elsewhere block the save.
        var errors = app.configuration.errorsBlocking(
            new, editedPath: profilePath, knownKeyIDs: Set(app.keys.map(\.id.rawValue)))
        if profile.id.isEmpty {
            errors.insert(ConfigIssue(.error, path: "\(profilePath).id", "must not be empty"), at: 0)
        }
        issues = errors
        guard errors.isEmpty else { return }
        app.apply(new) { saved in
            if saved { dismiss() }
        }
    }
}
#endif
