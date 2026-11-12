#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

extension Configuration {
    /// The errors that would stop a save (the same check `ConfigStore.save` makes).
    var blockingErrors: [ConfigIssue] {
        validate().filter { $0.severity == .error }
    }
}

/// The "Problems" section of an editor: every error with its path in the file.
struct ProblemsSection: View {
    let issues: [ConfigIssue]

    var body: some View {
        if !issues.isEmpty {
            Section {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            } header: {
                Label("Not saved: fix these first", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.errorText)
            }
        }
    }
}

/// An editor with unsaved changes: the back button becomes "Cancel" and asks before
/// discarding, so a swipe back cannot throw away a long edit.
struct UnsavedChangesGuard: ViewModifier {
    let isDirty: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var asking = false

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(isDirty)
            .toolbar {
                if isDirty {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { asking = true }
                    }
                }
            }
            .confirmationDialog("Discard your changes?", isPresented: $asking, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
    }
}

extension View {
    func unsavedChangesGuard(_ isDirty: Bool) -> some View {
        modifier(UnsavedChangesGuard(isDirty: isDirty))
    }
}

/// "This … no longer exists." for an editor whose item was removed (a hand edit, an import).
struct MissingItemView: View {
    let noun: String

    var body: some View {
        ContentUnavailableView(
            "Not found", systemImage: "questionmark.folder",
            description: Text("This \(noun) is no longer in config.toml."))
    }
}

/// A row that shows an action and opens the action sheet.
struct ActionSummaryRow: View {
    let title: String
    let action: Action?
    var hasProblem = false

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 12)
            if hasProblem {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.errorText)
            }
            Text(action?.summary ?? "None")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}
#endif
