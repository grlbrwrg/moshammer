#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// The settings screen: general options, the app lock, the lists that hosts choose from (key
/// bars, gesture maps, themes, Zellij actions), import/export, security and the config file.
/// Everything is read from and written to `config.toml` (ADR 0013).
struct SettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject private var lock: AppLockController
    @ObservedObject private var sync: ConfigSyncController

    init(app: AppModel) {
        self.app = app
        self.lock = app.lock
        self.sync = app.sync
    }

    private static let timeouts: [(seconds: Int, label: String)] = [
        (0, "Immediately"), (60, "After 1 minute"), (300, "After 5 minutes"), (900, "After 15 minutes"),
        (3600, "After 1 hour"),
    ]

    private var version: String { AppModel.versionText }

    private var lockEnabled: Binding<Bool> {
        Binding(
            get: { app.configuration.app.lockEnabled },
            set: { value in
                var new = app.configuration
                new.app.lockEnabled = value
                app.apply(new)
            })
    }

    /// The choices of the output frame rate, with a hand-written value among them.
    private static func outputRates(including current: Int) -> [Int] {
        Array(Set([15, 20, 30, 60, 120, current])).sorted()
    }

    private var lockTimeout: Binding<Int> {
        Binding(
            get: { app.configuration.app.lockTimeoutSeconds },
            set: { value in
                var new = app.configuration
                new.app.lockTimeoutSeconds = value
                app.apply(new)
            })
    }

    /// A binding to one `[app]` setting; a change is saved at once.
    private func appSetting<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { app.configuration.app[keyPath: keyPath] },
            set: { value in
                var new = app.configuration
                new.app[keyPath: keyPath] = value
                app.apply(new)
            })
    }

    /// Opens the Files app at the app's folder through the `shareddocuments` link: the
    /// folder's file URL with its scheme swapped, percent-encoded and with the trailing slash
    /// of a folder (the earlier link was built from the bare path and opened nothing on the
    /// device). If iOS refuses the link, says where the folder is.
    private func revealInFiles() {
        let folder = app.configDirectory.absoluteString
        let link = folder.hasSuffix("/") ? folder : folder + "/"
        let notice = Notice(
            title: "Files did not open",
            message: "Open the Files app: Browse › On My iPhone › Moshammer. With the TestFlight app and a development build both installed, there are two Moshammer folders; each app has its own.")
        guard link.hasPrefix("file://"), let url = URL(string: "shareddocuments://" + link.dropFirst("file://".count)) else {
            app.notice = notice
            return
        }
        UIApplication.shared.open(url) { opened in
            if !opened { app.notice = notice }
        }
    }

    private var generalSection: some View {
        Section {
            Picker("Links open", selection: appSetting(\.linkOpenMode)) {
                Text("In the app").tag(LinkOpenMode.inApp)
                Text("In the browser").tag(LinkOpenMode.system)
                Text("Copy only").tag(LinkOpenMode.copy)
            }
            Picker("Default host", selection: appSetting(\.defaultProfile)) {
                Text("None").tag(String?.none)
                ForEach(app.configuration.profiles) { profile in
                    Text(profile.name).tag(String?.some(profile.id))
                }
            }
            Toggle("Key bar haptics", isOn: appSetting(\.keybarHaptics))
            Picker("Output frame rate", selection: appSetting(\.outputFPS)) {
                ForEach(Self.outputRates(including: app.configuration.app.outputFPS), id: \.self) { rate in
                    Text(rate >= 120 ? "No limit" : "\(rate) per second").tag(rate)
                }
            }
        } header: {
            Text("General")
        } footer: {
            Text("A tap on a link in the terminal opens http, https and mailto links only. The default host is saved in config.toml; opening it at launch comes in a later build. Haptics: a light tap for every key of the key bar. Output frame rate: how often streaming output is redrawn; lower saves battery, typing and scrolling are not limited.")
        }
    }

    /// The speeds on offer, with the one from the file when it is another.
    private static func speechRates(including current: Double) -> [Double] {
        let rates = [0.75, 1, 1.1, 1.25, 1.4, 1.5, 1.75, 2]
        return rates.contains(current) ? rates : (rates + [current]).sorted()
    }

    private var walkingSection: some View {
        Section {
            Toggle(isOn: appSetting(\.walkingMode)) {
                HStack(spacing: 8) {
                    Text("Walking mode")
                    BetaBadge()
                }
            }
            if app.configuration.app.walkingMode {
                Toggle("Read back before sending", isOn: appSetting(\.walkingReadBack))
                Picker("“Stop” ends a read-out", selection: appSetting(\.walkingTalkOver)) {
                    Text("With headphones").tag(WalkingTalkOver.headphones)
                    Text("Always").tag(WalkingTalkOver.always)
                    Text("Never").tag(WalkingTalkOver.off)
                }
                Picker("Speaking speed", selection: appSetting(\.walkingSpeechRate)) {
                    ForEach(Self.speechRates(including: app.configuration.app.walkingSpeechRate), id: \.self) { rate in
                        Text(rate == 1 ? "Normal" : "\(rate.formatted()) ×").tag(rate)
                    }
                }
            }
        } header: {
            Text("Walking mode")
        } footer: {
            Text("Beta: walking mode is still changing, and how it behaves may change from one build to the next. For a walk with the phone in a pocket: what Claude Code says in the Zellij panes you choose is read aloud, without code blocks, and you answer by voice or after the headphone button. Start it from the home screen or the session drawer while a session is open. The host needs Zellij 0.44 or newer and Linux. “Stop” ends a read-out: say “stop” while an agent speaks and the rest of its turn is skipped, as with the headphone button; after the tone you can reply. Other talk and noise do not stop it. On the speaker the microphone hears the read-out too, so with “Always” an agent that says “stop” may stop itself. Both apply from the next walk. Read back: a message is repeated before it is sent, and “cancel” or the headphone button drops it.")
        }
    }

    private var customiseSection: some View {
        Section {
            NavigationLink(value: HomeRoute.appearance(.newHosts)) {
                LabeledContent("New hosts", value: HostSetup(app.configuration).startupTitle)
            }
            NavigationLink(value: HomeRoute.appearance(.list(.keyBar))) {
                LabeledContent("Key bars", value: "\(app.configuration.keyBars.count)")
            }
            NavigationLink(value: HomeRoute.appearance(.list(.menu))) {
                LabeledContent("Menus", value: app.configuration.menus.isEmpty ? "Built-in" : "\(app.configuration.menus.count)")
            }
            NavigationLink(value: HomeRoute.appearance(.list(.gestureMap))) {
                LabeledContent("Gesture maps", value: "\(app.configuration.gestureMaps.count)")
            }
            NavigationLink(value: HomeRoute.appearance(.list(.theme))) {
                LabeledContent("Themes", value: "\(app.configuration.themes.count)")
            }
            NavigationLink(value: HomeRoute.appearance(.zellijActions)) {
                LabeledContent("Zellij actions", value: "\(app.configuration.zellijActions.count)")
            }
        } header: {
            Text("Keys, gestures, appearance")
        } footer: {
            Text("New hosts: what a host added with + starts with. Each host picks its key bar, gesture map and theme in the host editor, which also has the scroll settings. Sessions that are already open keep their key bar and gestures; a saved theme shows at once.")
        }
    }

    var body: some View {
        Form {
            generalSection
            walkingSection
            customiseSection
            Section {
                Toggle("Lock the app", isOn: lockEnabled)
                Picker("Lock when in the background", selection: lockTimeout) {
                    ForEach(Self.timeouts, id: \.seconds) { option in
                        Text(option.label).tag(option.seconds)
                    }
                    let current = app.configuration.app.lockTimeoutSeconds
                    if !Self.timeouts.contains(where: { $0.seconds == current }) {
                        Text("After \(current) seconds").tag(current)
                    }
                }
                .disabled(!app.configuration.app.lockEnabled)
            } header: {
                Text("App lock")
            } footer: {
                if lock.authenticationAvailable {
                    Text(
                        "Asks for Face ID (or the passcode) when the app opens, and when it returns from the background after this time. Connections are not closed by the lock."
                    )
                } else {
                    Text(
                        "This iPhone has no passcode, so the app cannot be locked. Set a passcode in the Settings app to use the lock."
                    )
                    .foregroundStyle(Color.warningText)
                }
            }

            Section("Security") {
                NavigationLink(value: HomeRoute.keys) {
                    LabeledContent("Keys", value: "\(app.keys.count)")
                }
                NavigationLink("Known hosts", value: HomeRoute.knownHosts)
            }

            Section {
                LabeledContent("File", value: "config.toml")
                Button("Reveal in Files") { revealInFiles() }
                NavigationLink("Import and export", value: HomeRoute.appearance(.importExport))
                Button("Reload config file") { app.reloadConfig() }
                NavigationLink(value: HomeRoute.appearance(.configSync)) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Config sync")
                            if sync.needsAttention {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(Color.warningText)
                                    .accessibilityLabel("Needs review")
                            }
                        }
                        Text(sync.statusLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                if app.isReadOnly {
                    Label("Defaults are open; config.toml has errors and is not written.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.warningText)
                }
            } header: {
                Text("Config file")
            } footer: {
                Text(
                    "All settings live in config.toml, in the Files app under On My iPhone › Moshammer. You can edit it by hand; the app loads it again when it comes to the foreground. Saving from the app rewrites the file (comments are lost) and keeps the previous one as config.toml.bak. A copy is kept in the Keychain and survives reinstalling the app (Import and export). Config sync, off by default, keeps the file on one of your hosts as well, so that a coding agent there can edit it."
                )
            }

            if !app.configWarnings.isEmpty {
                Section("Config warnings") {
                    ForEach(Array(app.configWarnings.enumerated()), id: \.offset) { _, issue in
                        ConfigIssueRow(issue: issue)
                    }
                }
            }

            Section {
                LabeledContent("Version", value: version)
                NavigationLink("Licenses") { LicensesView() }
            } header: {
                Text("About")
            } footer: {
                Text(
                    "Moshammer has no analytics and no crash reporting. It connects to your hosts, and nothing else; iOS downloads a speech model from Apple when you ask for one."
                )
            }
        }
        .navigationTitle("Settings")
    }
}
#endif
