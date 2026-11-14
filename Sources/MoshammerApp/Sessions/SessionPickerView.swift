#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// The session drawer (PLAN M5 "switcher"): a sheet over the terminal with the live
/// sessions (state, last activity, badges), and "New session" with the host profiles and
/// their Zellij sessions. Opened from the ⋯ menu, the key bar's `open_session_picker`
/// action or a gesture mapped to it.
struct SessionPickerView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var manager: SessionManager
    @State private var zellijProfile: Profile?

    var body: some View {
        NavigationStack {
            List {
                LiveSessionsSection(manager: manager) { id in
                    manager.activate(id)
                    manager.pickerShown = false
                }
                // The start screen covers the whole app: it comes up once this sheet is
                // gone (`TerminalScreen`).
                WalkingEntrySection(app: app) {
                    app.walking.startPending = true
                    manager.pickerShown = false
                }
                Section {
                    ForEach(app.configuration.profiles) { profile in
                        HStack {
                            Button {
                                if manager.open(profile) != nil { manager.pickerShown = false }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                    Text(
                                        manager.canOpen(profile)
                                            ? "\(profile.user)@\(profile.host)" : "Unsupported transport"
                                    )
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!manager.canOpen(profile))
                            Button {
                                zellijProfile = profile
                            } label: {
                                Label("Zellij sessions…", systemImage: "square.grid.2x2")
                                    .labelStyle(.iconOnly)
                                    .frame(width: 44, height: 36)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("New session")
                } footer: {
                    Text("Tap a host for another session with its startup command, or the grid symbol to pick or create a Zellij session there.")
                }
            }
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        manager.showHome()
                    } label: {
                        Label("Hosts", systemImage: "house")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { manager.pickerShown = false }
                }
            }
            .navigationDestination(
                isPresented: Binding(get: { zellijProfile != nil }, set: { if !$0 { zellijProfile = nil } })
            ) {
                if let profile = zellijProfile {
                    ZellijPickerView(manager: manager, profile: profile) { manager.pickerShown = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

/// The live sessions as a list section, on the home screen and in the session drawer.
struct LiveSessionsSection: View {
    @ObservedObject var manager: SessionManager
    let onSelect: (SessionID) -> Void

    var body: some View {
        if !manager.sessions.isEmpty {
            Section("Live sessions") {
                ForEach(Array(manager.sessions.enumerated()), id: \.element.id) { index, session in
                    Button {
                        onSelect(session.id)
                    } label: {
                        SessionRow(
                            session: session, entry: manager.entry(session.id),
                            isActive: session.id == manager.activeID, position: index + 1)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            manager.close(session.id)
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        if session.moshFallback != nil {
                            Button {
                                session.retryMosh()
                            } label: {
                                Label("Retry Mosh", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .tint(.purple)
                        }
                    }
                    .contextMenu {
                        if session.moshFallback != nil {
                            Button {
                                session.retryMosh()
                            } label: {
                                Label("Retry Mosh", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        if !session.phase.isConnected {
                            Button {
                                session.retry()
                            } label: {
                                Label("Reconnect now", systemImage: "arrow.clockwise")
                            }
                        }
                        Button(role: .destructive) {
                            manager.close(session.id)
                        } label: {
                            Label("Close session", systemImage: "xmark")
                        }
                    }
                }
            }
        }
    }
}

/// The Zellij sessions of a host (PLAN M5): lists them over an exec channel, attaches to
/// the chosen one or creates one with a typed name. The session that opens runs
/// `zellij attach [-c] <name>` instead of the profile's startup command.
struct ZellijPickerView: View {
    @ObservedObject var manager: SessionManager
    let profile: Profile
    /// Called after a session was opened.
    let onOpened: () -> Void

    private enum Load: Equatable {
        case loading
        case listed([ZellijSession])
        case zellijMissing
        case passwordNeeded
        case failed(String)
    }

    @State private var load = Load.loading
    @State private var newName = ""
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        List {
            switch load {
            case .loading:
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Asking \(profile.host)…").foregroundStyle(.secondary)
                    }
                }
            case .listed(let sessions):
                Section {
                    if sessions.isEmpty {
                        Text("No Zellij sessions on this host yet.").foregroundStyle(.secondary)
                    }
                    ForEach(sessions) { session in
                        Button {
                            attach(session.name, create: false)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.name).font(.body.monospaced())
                                if !session.subtitle.isEmpty {
                                    Text(session.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Attach")
                } footer: {
                    if sessions.contains(where: \.isExited) {
                        Text("Attaching to an exited session resurrects it from Zellij's cache.")
                    }
                }
                createSection
            case .zellijMissing:
                Section {
                    Label(
                        "zellij was not found on \(profile.host). It has to be on the PATH of your login shell.",
                        systemImage: "exclamationmark.triangle")
                    Button("Try again") { Task { await refresh() } }
                }
            case .passwordNeeded:
                Section {
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { Task { await refresh(typed: password) } }
                    Button("Sign in") { Task { await refresh(typed: password) } }
                        .disabled(password.isEmpty)
                } header: {
                    Text("Password for \(profile.user)@\(profile.host)")
                } footer: {
                    Text("Used to list the sessions and kept in memory until the app ends. Not saved.")
                }
            case .failed(let message):
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button("Try again") { Task { await refresh() } }
                }
                createSection
            }
        }
        .navigationTitle("Zellij · \(profile.name)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(load == .loading)
            }
        }
        .task { await refresh() }
    }

    private var createSection: some View {
        Section {
            TextField("Session name", text: $newName)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit { attach(newName, create: true) }
            Button("Create and attach") { attach(newName, create: true) }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("New Zellij session")
        } footer: {
            if let problem {
                Text(problem).foregroundStyle(Color.errorText)
            } else {
                Text("Attaches if a session with this name exists, otherwise creates it.")
            }
        }
    }

    private func refresh(typed: String? = nil) async {
        load = .loading
        let result = await manager.listZellijSessions(for: profile, password: typed)
        password = ""
        switch result {
        case .success(.sessions(let sessions)): load = .listed(sessions)
        case .success(.zellijMissing): load = .zellijMissing
        case .success(.failed(let message)): load = .failed(message)
        case .failure(.passwordNeeded): load = .passwordNeeded
        case .failure(.message(let message)): load = .failed(message)
        }
    }

    private func attach(_ name: String, create: Bool) {
        do {
            let command =
                try create
                ? ZellijSessions.attachOrCreateCommand(name: name) : ZellijSessions.attachCommand(name: name)
            let detail = name.trimmingCharacters(in: .whitespaces)
            problem = nil
            if manager.open(profile, startup: SessionStartup(command: command, detail: detail)) != nil { onOpened() }
        } catch {
            problem = error.userMessage
        }
    }
}
#endif
