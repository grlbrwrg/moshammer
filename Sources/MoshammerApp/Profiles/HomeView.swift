#if canImport(UIKit)
import KeyStore
import MoshammerConfig
import SessionKit
import SwiftUI

/// Where the home screen's navigation stack can go.
enum HomeRoute: Hashable {
    case newProfile
    case editProfile(String)
    case keys
    case keyDetail(SSHKeyID)
    case settings
    case knownHosts
    /// The M9 settings screens: key bars, gesture maps, themes, Zellij actions, import/export.
    case appearance(AppearanceRoute)
}

/// The home screen: the live sessions, then the host profiles. Tap connects; swipe to edit,
/// duplicate or delete, or to pick a Zellij session.
struct HomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var manager: SessionManager
    @ObservedObject private var sync: ConfigSyncController
    @State private var path: [HomeRoute] = []
    @State private var profileToDelete: Profile?
    /// A tapped profile that already has a live session: switch to it, or open another?
    @State private var profileWithSession: Profile?
    @State private var zellijProfile: Profile?

    init(app: AppModel, manager: SessionManager) {
        self.app = app
        self.manager = manager
        self.sync = app.sync
    }

    var body: some View {
        NavigationStack(path: $path) {
            profileList
                .navigationTitle("Moshammer")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        NavigationLink(value: HomeRoute.settings) {
                            // A dot on the gear: a config change from the sync host waits
                            // for review (ADR 0017).
                            Label(
                                sync.needsAttention ? "Settings, config changes to review" : "Settings",
                                systemImage: sync.needsAttention ? "gearshape.badge" : "gearshape")
                        }
                        NavigationLink(value: HomeRoute.keys) {
                            Label("Keys", systemImage: "key")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink(value: HomeRoute.newProfile) {
                            Label("Add host", systemImage: "plus")
                        }
                    }
                }
                .navigationDestination(for: HomeRoute.self) { route in
                    switch route {
                    case .newProfile: ProfileEditorView(app: app, profileID: nil)
                    case .editProfile(let id): ProfileEditorView(app: app, profileID: id)
                    case .keys: KeysView(app: app)
                    case .keyDetail(let id): KeyDetailView(app: app, keyID: id)
                    case .settings: SettingsView(app: app)
                    case .knownHosts: KnownHostsView(store: app.knownHosts)
                    case .appearance(let route): AppearanceDestination(app: app, route: route)
                    }
                }
        }
        .modifier(ConfigSaveAlerts(app: app))
        .background {
            // Its own view: the list already carries the delete dialog.
            Color.clear
                .confirmationDialog(
                    "“\(profileWithSession?.name ?? "")” has a live session",
                    isPresented: Binding(get: { profileWithSession != nil }, set: { if !$0 { profileWithSession = nil } }),
                    titleVisibility: .visible, presenting: profileWithSession
                ) { profile in
                    Button("Switch to it") {
                        if let session = manager.sessions(forProfile: profile.id).first { manager.showTerminal(session.id) }
                    }
                    Button("Open another") { manager.open(profile) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Another session runs the profile's startup command again; with Zellij both show the same session.")
                }
        }
        .sheet(item: $zellijProfile) { profile in
            NavigationStack {
                ZellijPickerView(manager: manager, profile: profile) { zellijProfile = nil }
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Cancel") { zellijProfile = nil }
                        }
                    }
            }
        }
    }

    /// Tap on a profile. With a live session of that profile the user chooses; the first
    /// (default) choice is to switch to it, because a second connection to the same Zellij
    /// session is the rarer wish.
    private func connect(_ profile: Profile) {
        if manager.sessions(forProfile: profile.id).isEmpty {
            manager.open(profile)
        } else {
            profileWithSession = profile
        }
    }

    @ViewBuilder private var profileList: some View {
        let profiles = app.configuration.profiles
        List {
            if app.isReadOnly {
                Section {
                    Label(
                        "Built-in defaults are open because config.toml has errors. Changes are not saved.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(Color.warningText)
                    Button("Retry loading config.toml") { app.reloadConfig() }
                }
            }
            if sync.needsAttention {
                Section {
                    NavigationLink(value: HomeRoute.appearance(.configSync)) {
                        Label(sync.statusLine, systemImage: "arrow.triangle.2.circlepath")
                            .font(.footnote)
                            .foregroundStyle(Color.warningText)
                    }
                } header: {
                    Text("Config sync")
                }
            }
            if let error = app.keysError {
                Section {
                    Text("The SSH keys could not be read from the Keychain. \(error)")
                        .font(.footnote)
                        .foregroundStyle(Color.errorText)
                    Button("Try again") { Task { await app.refreshKeys() } }
                }
            }
            LiveSessionsSection(manager: manager) { manager.showTerminal($0) }
            if !manager.sessions.isEmpty {
                WalkingEntrySection(app: app) { app.walking.startShown = true }
            }
            Section {
                ForEach(profiles) { profile in
                    Button {
                        connect(profile)
                    } label: {
                        ProfileRow(profile: profile, key: app.key(id: profile.sshKey))
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            profileToDelete = profile
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            path.append(.editProfile(profile.id))
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .tint(.blue)
                        Button {
                            app.duplicateProfile(id: profile.id)
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                        }
                        .tint(.gray)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            zellijProfile = profile
                        } label: {
                            Label("Zellij sessions…", systemImage: "square.grid.2x2")
                        }
                        .tint(.indigo)
                    }
                    .contextMenu {
                        Button {
                            zellijProfile = profile
                        } label: {
                            Label("Zellij sessions…", systemImage: "square.grid.2x2")
                        }
                        Button {
                            manager.open(profile)
                        } label: {
                            Label("Open new session", systemImage: "plus.rectangle.on.rectangle")
                        }
                        Button {
                            path.append(.editProfile(profile.id))
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        Button {
                            app.duplicateProfile(id: profile.id)
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                        }
                        Button(role: .destructive) {
                            profileToDelete = profile
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                if !profiles.isEmpty {
                    Text(
                        "Tap a host to connect. Swipe left to edit, duplicate or delete; swipe right or long-press for its Zellij sessions."
                    )
                }
            }
        }
        .overlay {
            if profiles.isEmpty, !app.isReadOnly {
                ContentUnavailableView {
                    Label("No hosts yet", systemImage: "server.rack")
                } description: {
                    Text(
                        "Tap + to add a host. To sign in with a key, create one under Keys (the key symbol) and add its public key to ~/.ssh/authorized_keys on the server. Without a key the app asks for the password."
                    )
                } actions: {
                    Button("Add host") { path.append(.newProfile) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .confirmationDialog(
            "Delete “\(profileToDelete?.name ?? "")”?",
            isPresented: Binding(get: { profileToDelete != nil }, set: { if !$0 { profileToDelete = nil } }),
            titleVisibility: .visible, presenting: profileToDelete
        ) { profile in
            Button("Delete host", role: .destructive) { app.deleteProfile(id: profile.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The profile and its saved password (if any) are removed. Keys and known hosts are kept.")
        }
    }
}

/// One profile in the list: name, `user@host:port`, how it signs in, and the transport.
private struct ProfileRow: View {
    let profile: Profile
    let key: SSHKeyMetadata?

    private var authText: String {
        guard profile.sshKey != nil else { return "Password" }
        return key.map { "Key: \($0.name)" } ?? "Key missing"
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                    .font(.headline)
                Text("\(profile.user)@\(profile.host):\(String(profile.port))")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(authText)
                    .font(.caption)
                    .foregroundStyle(profile.sshKey != nil && key == nil ? Color.errorText : Color.secondary)
            }
            Spacer(minLength: 8)
            Text(profile.transport == .ssh ? "SSH" : "Mosh")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (profile.transport == .ssh ? Color.blue : Color.purple).opacity(0.18), in: Capsule())
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Connects")
    }
}
#endif
