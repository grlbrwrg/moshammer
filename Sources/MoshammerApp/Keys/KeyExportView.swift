#if canImport(UIKit)
import KeyStore
import SwiftUI

/// Exports one software key as an OpenSSH private key file encrypted with a passphrase
/// (ADR 0030), through the share sheet. Opened after Face ID or the passcode; the file is
/// removed from `tmp` when the share sheet closes.
struct KeyExportView: View {
    @ObservedObject var app: AppModel
    let key: SSHKeyMetadata

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var working = false
    @State private var file: ExportFile?
    @State private var failure: String?
    @FocusState private var focus: Field?

    private enum Field { case passphrase, confirmation }

    private var problem: KeyExportPassphrase.Problem? {
        KeyExportPassphrase.problem(passphrase, confirmation: confirmation)
    }

    private var fileName: String { KeyExportPassphrase.fileName(type: key.type, name: key.name) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphrase)
                        .focused($focus, equals: .passphrase)
                        .submitLabel(.next)
                        .onSubmit { focus = .confirmation }
                    SecureField("Passphrase again", text: $confirmation)
                        .focused($focus, equals: .confirmation)
                        .submitLabel(.done)
                        .onSubmit { if problem == nil { export() } }
                } header: {
                    Text("Protect the file")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            "The file is encrypted with this passphrase (at least \(KeyExportPassphrase.minimumLength) characters). Without it the file is useless, and Moshammer cannot recover it. Use a long one: whoever gets the file can try passphrases as long as they like."
                        )
                        if let hint {
                            Text(hint).foregroundStyle(Color.warningText)
                        }
                    }
                }
                Section {
                    LabeledContent("File", value: fileName)
                        .font(.body.monospaced())
                } footer: {
                    Text(
                        "An OpenSSH private key file, as ssh-keygen writes it. On a computer, `ssh-keygen -y -f \(fileName)` asks for the passphrase and prints the public key; Moshammer on another iPhone imports it under Settings › Keys. The share sheet sends it where you choose: Save to Files, AirDrop, …"
                    )
                }
                if let failure {
                    Section {
                        Text(failure)
                            .font(.footnote)
                            .foregroundStyle(Color.errorText)
                    }
                }
            }
            .navigationTitle("Export private key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Export") { export() }
                            .disabled(problem != nil)
                    }
                }
            }
            .disabled(working)
            .onAppear { focus = .passphrase }
            .sheet(item: $file, onDismiss: finished) { ActivityView(items: [$0.url]) }
        }
        .interactiveDismissDisabled(working)
    }

    /// Says what is missing once there is something to say: not while the first field is
    /// still being typed.
    private var hint: String? {
        switch problem {
        case .tooShort? where !passphrase.isEmpty && focus != .passphrase:
            "At least \(KeyExportPassphrase.minimumLength) characters."
        case .mismatch? where !confirmation.isEmpty:
            "The two entries differ."
        default:
            nil
        }
    }

    private func export() {
        guard problem == nil, !working else { return }
        failure = nil
        working = true
        focus = nil
        Task {
            defer { working = false }
            do {
                let bytes = try await app.keyStore.exportOpenSSHPrivateKey(key.id, passphrase: passphrase)
                guard let written = ExportFile.make(bytes.copyData(), named: fileName) else {
                    failure = "The file could not be written."
                    return
                }
                passphrase = ""
                confirmation = ""
                file = written
            } catch {
                failure = "The key could not be exported. \(error)"
            }
        }
    }

    /// The share sheet is closed: it has sent or saved the file by now.
    private func finished() {
        ExportFile.removeAll()
        dismiss()
    }
}
#endif
