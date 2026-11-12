#if canImport(UIKit)
import SwiftUI

/// Asks for the login password while a connection waits. The password goes to the session in
/// memory only; "Save in Keychain" stores it for this profile once the server accepted it.
struct PasswordPromptView: View {
    let prompt: PasswordPrompt
    /// `nil` = cancelled. The flag is the "Save in Keychain" choice.
    let onAnswer: (String?, Bool) -> Void

    @State private var password = ""
    @State private var save = false
    @FocusState private var focused: Bool

    private var explanation: String {
        switch prompt.reason {
        case .passwordProfile:
            "Enter the password for \(prompt.endpoint)."
        case .keyRefused:
            "The server did not accept this profile's SSH key. You can sign in to \(prompt.endpoint) with the password instead."
        case .savedPasswordRejected:
            "The saved password for \(prompt.endpoint) was not accepted. Enter the current one."
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("Password")
                    .font(.headline)
                Text(explanation)
                    .font(.subheadline)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit { submit() }
                    .padding(10)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                Toggle("Save in Keychain", isOn: $save)
                    .font(.subheadline)
                Text(
                    save
                        ? "Stored on this iPhone only, for this profile, once the server accepted it."
                        : "Not stored: kept in memory until the app ends, for reconnects of this host."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                HStack {
                    Button("Cancel", role: .cancel) { onAnswer(nil, false) }
                        .buttonStyle(.bordered)
                    Spacer()
                    Button("Sign in") { submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(password.isEmpty)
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
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        let typed = password
        password = ""
        onAnswer(typed, save)
    }
}
#endif
