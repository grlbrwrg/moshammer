#if canImport(UIKit)
import KeyStore
import SwiftUI
import UniformTypeIdentifiers

/// Imports an OpenSSH private key (`-----BEGIN OPENSSH PRIVATE KEY-----`): pasted or picked
/// from the Files app, with the passphrase if the file is encrypted. The key text is held in
/// this sheet only until it is imported or the sheet is closed, and is never logged.
struct KeyImportView: View {
    @ObservedObject var app: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var name = ""
    @State private var passphrase = ""
    @State private var picking = false
    @State private var working = false
    @State private var failure: String?
    @State private var sourceName: String?

    /// Key files are a few hundred bytes; anything large is not one.
    private static let maximumFileSize = 64 * 1024

    private var isEncrypted: Bool { (try? OpenSSHPrivateKey.isEncrypted(text)) ?? false }
    private var looksLikeKey: Bool { OpenSSHPrivateKey.isOpenSSHPrivateKey(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Choose file…") { picking = true }
                    Button("Paste from clipboard") {
                        if let pasted = AppLockController.withSystemPromptExpected({ UIPasteboard.general.string }) {
                            text = pasted
                            sourceName = nil
                            failure = nil
                        } else {
                            failure = "The clipboard has no text."
                        }
                    }
                    if text.isEmpty {
                        Text("No key yet.")
                            .foregroundStyle(.secondary)
                    } else if looksLikeKey {
                        Label(
                            (sourceName.map { "\($0): " } ?? "") + (isEncrypted ? "OpenSSH key, passphrase protected" : "OpenSSH key, no passphrase"),
                            systemImage: "checkmark.circle"
                        )
                        .font(.footnote)
                    } else {
                        Label(
                            "This is not an OpenSSH private key. It must start with -----BEGIN OPENSSH PRIVATE KEY-----. Older PEM keys can be converted with: ssh-keygen -p -f <file>",
                            systemImage: "xmark.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(Color.errorText)
                    }
                    if !text.isEmpty {
                        Button("Clear", role: .destructive) {
                            text = ""
                            passphrase = ""
                            sourceName = nil
                            failure = nil
                        }
                    }
                } header: {
                    Text("Private key")
                } footer: {
                    Text("Supported: Ed25519 and ECDSA P-256 keys in OpenSSH format. RSA keys are not supported.")
                }
                if isEncrypted {
                    Section("Passphrase") {
                        SecureField("Passphrase of the key file", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                Section {
                    TextField("Name (default: the key's comment)", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("The key is stored in this iPhone's Keychain without the passphrase; the app lock and the device passcode protect it.")
                }
                if let failure {
                    Section {
                        Text(failure)
                            .font(.footnote)
                            .foregroundStyle(Color.errorText)
                    }
                }
            }
            .navigationTitle("Import key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { runImport() }
                        .disabled(working || !looksLikeKey || (isEncrypted && passphrase.isEmpty))
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let url): read(url)
                case .failure: failure = "The file could not be opened."
                }
            }
        }
        .interactiveDismissDisabled(working)
    }

    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        failure = nil
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= Self.maximumFileSize else {
                failure = "The file is too large to be a private key."
                return
            }
            let data = try Data(contentsOf: url)
            guard let contents = String(data: data, encoding: .utf8) else {
                failure = "The file is not a text file. Choose the private key file (not the .pub file) in OpenSSH format."
                return
            }
            text = contents
            sourceName = url.lastPathComponent
        } catch {
            failure = "The file could not be read."
        }
    }

    private func runImport() {
        let chosenName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = sourceName ?? "imported-key"
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                // An empty name falls back to the key's comment, then to the file name.
                let imported = try await app.importKey(
                    text: text, passphrase: isEncrypted ? passphrase : nil, name: chosenName.isEmpty ? nil : chosenName)
                if imported.name.trimmingCharacters(in: .whitespaces).isEmpty {
                    await app.renameKey(imported.id, to: app.suggestedKeyName(fallbackName))
                }
                text = ""
                passphrase = ""
                dismiss()
            } catch let error as OpenSSHKeyError {
                failure = error.description
            } catch {
                failure = "The key could not be stored. \(error)"
            }
        }
    }
}
#endif
