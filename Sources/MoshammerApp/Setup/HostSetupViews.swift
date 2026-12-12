#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

// The first launch's setup and Settings › New hosts (ADR 0029). Both edit a `HostSetup`, which
// becomes `[new_hosts]`: what a host added with + starts with. Existing hosts never change.

/// The first screen of a fresh install: how the app will be used.
struct FirstLaunchSetupView: View {
    @ObservedObject var app: AppModel
    @State private var building = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("How will you use Moshammer?")
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("This sets what a new host starts with. Every part can be changed later, for each host or in Settings › New hosts.")
                        .foregroundStyle(.secondary)

                    SetupChoiceButton(
                        title: "Coding agents in Zellij", symbol: "rectangle.split.3x1",
                        detail: "Each host opens its Zellij session, which keeps running when the connection drops. The key bar has Zellij's tab keys, /clear and the microphone; a swipe changes the tab. Needs Zellij on the host."
                    ) { app.finishSetup(.codingAgentsInZellij) }

                    SetupChoiceButton(
                        title: "Plain shell", symbol: "terminal",
                        detail: "A login shell on each host, nothing to install. The key bar has arrows and Ctrl keys; a drag scrolls back through the output; two fingers switch between open sessions."
                    ) { app.finishSetup(.plainShell) }

                    SetupChoiceButton(
                        title: "Build my own", symbol: "slider.horizontal.3",
                        detail: "Choose what runs after login, the key bar, swipes, scrolling and the look, one step at a time. Starts from Plain shell."
                    ) { building = true }
                }
                .padding()
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $building) {
                HostSetupWizard(configuration: app.configuration) { app.finishSetup($0) }
            }
        }
        .modifier(ConfigSaveAlerts(app: app))
    }
}

private struct SetupChoiceButton: View {
    let title: String
    let symbol: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(width: 32)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}

/// "Build my own": one step per screen, starting from Plain shell.
struct HostSetupWizard: View {
    let configuration: Configuration
    let onFinish: (HostSetup) -> Void
    @State private var setup = HostSetup.plainShell
    @State private var step = 0

    private static let steps = ["After login", "Key bar", "Swipes", "Scrolling", "Look"]

    var body: some View {
        Form {
            switch step {
            case 0: StartupSection(setup: $setup)
            case 1: KeyBarSection(setup: $setup, configuration: configuration)
            case 2: SwipesSection(setup: $setup, configuration: configuration)
            case 3: ScrollSection(setup: $setup)
            default: LookSection(setup: $setup, configuration: configuration)
            }
        }
        .navigationTitle(Self.steps[step])
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(Self.steps[step]).font(.headline)
                    Text("Step \(step + 1) of \(Self.steps.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .bottomBar) {
                HStack {
                    if step > 0 {
                        Button("Back") { step -= 1 }
                    }
                    Spacer()
                    if step < Self.steps.count - 1 {
                        Button("Next") { step += 1 }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Done") { onFinish(setup) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .animation(.default, value: step)
    }
}

/// Settings › New hosts: every step on one page.
struct NewHostsView: View {
    @ObservedObject var app: AppModel
    @State private var setup = HostSetup.plainShell
    @State private var loaded = false

    var body: some View {
        Form {
            StartupSection(setup: $setup)
            KeyBarSection(setup: $setup, configuration: app.configuration)
            SwipesSection(setup: $setup, configuration: app.configuration)
            ScrollSection(setup: $setup)
            LookSection(setup: $setup, configuration: app.configuration)
            Section {
            } footer: {
                Text("What a host added with + starts with; each host can change all of it in its editor. Hosts you already have keep their settings. In config.toml: [new_hosts].")
            }
        }
        .navigationTitle("New hosts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { app.apply(setup.applied(to: app.configuration)) }
                    .disabled(setup == HostSetup(app.configuration))
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            setup = HostSetup(app.configuration)
        }
    }
}

// MARK: - The steps

extension HostSetup {
    /// The short name of what runs after login, for Settings' "New hosts" row.
    var startupTitle: String {
        switch startup {
        case .plainShell: "Plain shell"
        case .zellij: "Zellij"
        case .command: "Own command"
        }
    }
}

private enum StartupKind: Hashable {
    case plainShell, zellij, command
}

private struct StartupSection: View {
    @Binding var setup: HostSetup

    private var kind: Binding<StartupKind> {
        Binding(
            get: {
                switch setup.startup {
                case .plainShell: .plainShell
                case .zellij: .zellij
                case .command: .command
                }
            },
            set: { new in
                switch new {
                case .plainShell: setup.chooseStartup(.plainShell)
                case .zellij: setup.chooseStartup(.zellij)
                case .command:
                    if case .command = setup.startup { return }
                    setup.chooseStartup(.command("tmux new -A -s main"))
                }
            })
    }

    private var command: Binding<String> {
        Binding(
            get: { if case .command(let text) = setup.startup { text } else { "" } },
            set: { setup.startup = .command($0) })
    }

    var body: some View {
        Section {
            Picker("Runs after login", selection: kind) {
                Text("Plain shell").tag(StartupKind.plainShell)
                Text("Zellij").tag(StartupKind.zellij)
                Text("Another command").tag(StartupKind.command)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if case .command = setup.startup {
                TextField("Command", text: command, axis: .vertical)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        } header: {
            Text("After login")
        } footer: {
            switch setup.startup {
            case .plainShell:
                Text("Your login shell. Nothing has to be installed on the host; a lost connection ends the shell, and a reconnect starts a new one.")
            case .zellij:
                Text("zellij attach -c <host id>: attaches to the host's Zellij session, creating it if needed, so programs keep running when the connection drops. Needs Zellij on the host.")
            case .command:
                Text("Run on every new host as it is, for example another multiplexer. The key bar, swipes and scrolling that follow are suggestions for it.")
            }
        }
    }
}

/// Picks one id from a list; the chosen row has a checkmark.
private struct ChoiceRow: View {
    let title: String
    var detail: String?
    let isChosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isChosen {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// The file's entries first, then the presets it does not have (added when saved).
private func offered<T: Identifiable>(_ inFile: [T], _ presets: [T]) -> [T] where T.ID == String {
    inFile + presets.filter { preset in !inFile.contains { $0.id == preset.id } }
}

private struct KeyBarSection: View {
    @Binding var setup: HostSetup
    let configuration: Configuration

    private var bars: [KeyBar] { offered(configuration.keyBars, Presets.keyBarPresets) }

    var body: some View {
        Section {
            ForEach(bars) { bar in
                ChoiceRow(title: bar.name, isChosen: setup.keyBar == bar.id) { setup.keyBar = bar.id }
            }
            if let bar = bars.first(where: { $0.id == setup.keyBar }) {
                KeyBarPreview(keyBar: bar, zellijActions: configuration.zellijActions.isEmpty
                                ? Presets.zellijActions : configuration.zellijActions)
                    .frame(height: KeyBarPreview.height)
                    .listRowInsets(EdgeInsets())
                    .accessibilityLabel("Preview of \(bar.name)")
            }
        } header: {
            Text("Key bar")
        } footer: {
            Text("The row of keys above the keyboard. The page button at its end shows the next page. Settings › Key bars changes buttons or makes new bars.")
        }
    }
}

private struct SwipesSection: View {
    @Binding var setup: HostSetup
    let configuration: Configuration

    private var maps: [GestureMap] { offered(configuration.gestureMaps, Presets.gestureMapPresets) }

    private static func detail(_ map: GestureMap) -> String? {
        switch map.id {
        case Presets.defaultGestureMapID where map == Presets.defaultGestureMap:
            "A swipe changes the Zellij tab; two fingers switch between open sessions."
        case Presets.sessionsOnlyGestureMap.id where map == Presets.sessionsOnlyGestureMap:
            "Two fingers switch between open sessions; a one-finger swipe does nothing."
        default:
            nil
        }
    }

    var body: some View {
        Section {
            ForEach(maps) { map in
                ChoiceRow(title: map.name, detail: Self.detail(map), isChosen: setup.gestures == map.id) {
                    setup.gestures = map.id
                }
            }
        } header: {
            Text("Swipes")
        } footer: {
            Text("Swipes across the terminal. Settings › Gesture maps sets other gestures too: taps, a long press.")
        }
    }
}

private struct ScrollSection: View {
    @Binding var setup: HostSetup

    var body: some View {
        Section {
            ForEach(Presets.scrollPresets, id: \.id) { preset in
                ChoiceRow(title: preset.name, isChosen: setup.scroll == preset.settings) { setup.scroll = preset.settings }
            }
            if !Presets.scrollPresets.contains(where: { $0.settings == setup.scroll }) {
                ChoiceRow(title: "As in config.toml", isChosen: true) {}
            }
        } header: {
            Text("Scrolling")
        } footer: {
            Text("What a vertical drag does. Zellij, Neovim and less scroll on mouse-wheel events. In a plain shell the local scrollback holds what scrolled off the screen; it needs SSH (Mosh has none).")
        }
    }
}

private struct LookSection: View {
    @Binding var setup: HostSetup
    let configuration: Configuration

    private var themes: [Theme] { offered(configuration.themes, Presets.themePresets) }
    private var menus: [TerminalMenu] { offered(configuration.menus, Presets.menuPresets) }

    var body: some View {
        Section {
            Picker("Theme", selection: $setup.theme) {
                ForEach(themes) { Text($0.name).tag($0.id) }
            }
            if let theme = themes.first(where: { $0.id == setup.theme }) {
                ThemePreview(theme: theme)
                    .listRowInsets(EdgeInsets())
                    .accessibilityLabel("Preview of \(theme.name)")
            }
            Picker("Menu", selection: $setup.menu) {
                ForEach(menus) { Text($0.name).tag($0.id) }
            }
        } header: {
            Text("Look")
        } footer: {
            Text("The terminal's colours and font, and the ⋯ menu at its top right. Compact puts the view settings in a submenu and has a smaller button.")
        }
    }
}
#endif
