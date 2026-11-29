#if canImport(UIKit)
import SwiftUI
import Transport

/// First contact with a host: show the key type and fingerprint, and let the
/// user trust it or cancel. Covers the screen until answered.
struct HostKeyPromptView: View {
    let prompt: HostKeyPrompt
    let onAnswer: (Bool) -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("Unknown host")
                    .font(.headline)
                Text(
                    "\(prompt.host):\(prompt.port) is not known yet. Compare the fingerprint with the server's before trusting it."
                )
                .font(.subheadline)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Key type").font(.caption).foregroundStyle(.secondary)
                    Text(prompt.key.keyType).font(.footnote.monospaced())
                    Text("SHA256 fingerprint").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                    Text(prompt.key.fingerprintSHA256)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    // How to see the same fingerprint on the server: someone new to SSH
                    // has nothing to compare with otherwise.
                    if let command = prompt.key.fingerprintCommand {
                        Text("On the server, this prints it").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                        Text(command)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                }
                HStack {
                    Button("Cancel", role: .cancel) { onAnswer(false) }
                        .buttonStyle(.bordered)
                    Spacer()
                    Button("Trust") { onAnswer(true) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(24)
            .frame(maxWidth: 480)
        }
        // The terminal and the key bar behind the prompt are not reachable with VoiceOver.
        .accessibilityAddTraits(.isModal)
    }
}

/// The host is known with a different key. This screen blocks the connection
/// and deliberately has no way to continue: the only action is to close it.
/// Accepting a changed key takes a deliberate trip to Settings › Known hosts.
struct HostKeyMismatchView: View {
    let mismatch: HostKeyMismatch
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Host key mismatch", systemImage: "exclamationmark.shield.fill")
                    .font(.title2.bold())
                    .foregroundStyle(Color.errorText)
                Text(
                    "\(mismatch.host):\(mismatch.port) presented a different host key than the one stored for it. The connection was refused and nothing was sent to the server."
                )
                Text(
                    "Either the server's key was changed, or someone is intercepting the connection. Check with the server's administrator."
                )
                .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    Text(mismatch.knownFingerprints.count == 1 ? "Expected (stored key)" : "Expected (stored keys)")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(mismatch.knownFingerprints, id: \.self) { fingerprint in
                        Text(fingerprint)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                    Text("Presented now (\(mismatch.presented.keyType))")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
                    Text(mismatch.presented.fingerprintSHA256)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

                Text(
                    "If you know that the server's key was replaced, close this screen, delete the entry for \(mismatch.host):\(mismatch.port) under Settings › Known hosts, and connect again."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                Button("Close", action: onClose)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
            .padding(24)
        }
    }
}
#endif
