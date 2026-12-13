#if canImport(UIKit)
import KeyStore
import SwiftUI

extension SSHKeyType {
    /// A short label for lists.
    var displayName: String {
        switch self {
        case .ed25519: "Ed25519"
        case .ecdsaP256SecureEnclave: "ECDSA P-256 · Secure Enclave"
        case .ecdsaP256: "ECDSA P-256"
        }
    }
}

/// The stored SSH keys: generate, import, and open one for its public key.
struct KeysView: View {
    @ObservedObject var app: AppModel

    private enum NewKey: Identifiable {
        case ed25519
        case secureEnclave

        var id: Self { self }
    }

    @State private var naming: NewKey?
    @State private var newName = ""
    @State private var importing = false
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        List {
            if let error = app.keysError {
                Section {
                    Text("The keys could not be read from the Keychain. \(error)")
                        .font(.footnote)
                        .foregroundStyle(Color.errorText)
                    Button("Try again") { Task { await app.refreshKeys() } }
                }
            }
            Section {
                if app.keys.isEmpty, app.keysError == nil {
                    Text("No keys yet. Generate one below, then add its public key to ~/.ssh/authorized_keys on your servers.")
                        .foregroundStyle(.secondary)
                }
                ForEach(app.keys) { key in
                    NavigationLink(value: HomeRoute.keyDetail(key.id)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(key.name)
                                .font(.headline)
                            Text(key.type.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(key.fingerprint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Created \(key.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text(
                    "Private keys stay in this iPhone's Keychain (usable only while it is unlocked, never synced or backed up to another device), unless you export one yourself, protected by a passphrase. Secure Enclave keys cannot leave the chip at all."
                )
            }
            Section {
                Button("Generate Ed25519 key") { begin(.ed25519) }
                Button("Generate Secure Enclave key (P-256)") { begin(.secureEnclave) }
                    .disabled(!app.secureEnclaveAvailable)
                Button("Import OpenSSH private key…") { importing = true }
            } header: {
                Text("Add a key")
            } footer: {
                if !app.secureEnclaveAvailable {
                    Text("This device has no Secure Enclave, so only software keys are available.")
                }
            }
            .disabled(working)
            if let failure {
                Section {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(Color.errorText)
                }
            }
        }
        .navigationTitle("Keys")
        .alert(
            naming == .secureEnclave ? "New Secure Enclave key" : "New Ed25519 key",
            isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming
        ) { kind in
            TextField("Name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Generate") { generate(kind) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The name is also the comment at the end of the public key line.")
        }
        .sheet(isPresented: $importing) {
            KeyImportView(app: app)
        }
    }

    private func begin(_ kind: NewKey) {
        failure = nil
        newName = app.suggestedKeyName(kind == .secureEnclave ? "moshammer-enclave" : "moshammer-iphone")
        naming = kind
    }

    private func generate(_ kind: NewKey) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let type: SSHKeyType = kind == .secureEnclave ? .ecdsaP256SecureEnclave : .ed25519
        working = true
        Task {
            defer { working = false }
            do {
                _ = try await app.generateKey(type: type, name: name.isEmpty ? "moshammer" : name)
            } catch {
                failure = "The key could not be generated. \(error)"
            }
        }
    }
}

/// One key: its public half to copy or share, rename, delete.
struct KeyDetailView: View {
    @ObservedObject var app: AppModel
    let keyID: SSHKeyID

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var exporting = false

    var body: some View {
        if let key = app.keys.first(where: { $0.id == keyID }) {
            content(key)
        } else {
            Text("This key no longer exists.")
                .foregroundStyle(.secondary)
        }
    }

    private func content(_ key: SSHKeyMetadata) -> some View {
        let users = app.profiles(using: key.id)
        return List {
            Section {
                LabeledContent("Type", value: key.type.displayName)
                LabeledContent("Created", value: key.createdAt.formatted(date: .abbreviated, time: .shortened))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Fingerprint").font(.caption).foregroundStyle(.secondary)
                    Text(key.fingerprint)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
            Section {
                Text(key.authorizedKeysLine)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                Button(copied ? "Copied" : "Copy public key") {
                    UIPasteboard.general.string = key.authorizedKeysLine
                    copied = true
                }
                ShareLink("Share public key…", item: key.authorizedKeysLine)
            } header: {
                Text("Public key")
            } footer: {
                Text(
                    "Add this line to ~/.ssh/authorized_keys on the server, for example:\necho '<line>' >> ~/.ssh/authorized_keys"
                )
            }
            Section("Used by") {
                if users.isEmpty {
                    Text("No host uses this key.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(users) { profile in
                        Text(profile.name)
                    }
                }
            }
            Section {
                if key.type.isExportable {
                    Button("Export private key…") { confirmExport(key) }
                }
            } header: {
                Text("Private key")
            } footer: {
                Text(
                    key.type.isExportable
                        ? "Exports a copy as an OpenSSH key file protected by a passphrase, for a backup or another device. Asks for Face ID or the passcode first. Usually a better way to reach a server from a second device is a key of its own there."
                        : "The private key is bound to this iPhone's Secure Enclave and can never be exported. On another device, make a key there and add its public key to the server as well.")
            }
            Section {
                Button("Rename…") {
                    newName = key.name
                    renaming = true
                }
                Button("Delete key…", role: .destructive) { confirmDelete = true }
            }
        }
        .sheet(isPresented: $exporting) {
            KeyExportView(app: app, key: key)
        }
        .navigationTitle(key.name)
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename key", isPresented: $renaming) {
            TextField("Name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Rename") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task { await app.renameKey(key.id, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The name is the comment of the public key line. Lines already on servers keep the old comment; they still work.")
        }
        .confirmationDialog("Delete “\(key.name)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete key", role: .destructive) {
                app.deleteKey(key.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteWarning(users.map(\.name)))
        }
    }

    private func confirmExport(_ key: SSHKeyMetadata) {
        Task {
            if await AppLockController.confirmOwner(reason: "Export the private key “\(key.name)”") {
                exporting = true
            }
        }
    }

    private func deleteWarning(_ users: [String]) -> String {
        let base = "The private key is erased from this iPhone and cannot be recovered."
        guard !users.isEmpty else { return base }
        return base + " Used by: \(users.joined(separator: ", ")). These hosts switch to password sign-in."
    }
}
#endif
