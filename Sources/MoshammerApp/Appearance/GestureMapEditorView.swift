#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

extension MoshammerConfig.Gesture {
    var title: String {
        switch self {
        case .swipeLeft: "Swipe left"
        case .swipeRight: "Swipe right"
        case .twoFingerSwipeLeft: "Two-finger swipe left"
        case .twoFingerSwipeRight: "Two-finger swipe right"
        case .tap: "Tap"
        case .doubleTap: "Double tap"
        case .twoFingerTap: "Two-finger tap"
        case .longPress: "Touch and hold"
        }
    }
}

/// Edits one gesture map: for every gesture, no action or one made in the action editor.
struct GestureMapEditorView: View {
    @ObservedObject var app: AppModel
    let mapID: String

    private struct Editing: Identifiable {
        var gesture: MoshammerConfig.Gesture
        var id: String { gesture.rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft = GestureMap(id: "", name: "", actions: [:])
    @State private var original: GestureMap?
    @State private var loaded = false
    @State private var issues: [ConfigIssue] = []
    @State private var editing: Editing?
    @State private var export: ExportFile?

    private var mapPath: String {
        "gesture_maps[\(app.configuration.gestureMaps.firstIndex { $0.id == mapID } ?? 0)]"
    }

    var body: some View {
        Group {
            if loaded, original == nil {
                MissingItemView(noun: "gesture map")
            } else {
                form
            }
        }
        .navigationTitle(draft.name.isEmpty ? "Gesture map" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(original == nil || draft == original)
            }
        }
        .unsavedChangesGuard(original != nil && draft != original)
        .onAppear { load() }
        .sheet(item: $editing) { item in
            ActionSheet(
                title: item.gesture.title, action: draft[item.gesture], allowsNone: true,
                zellijNames: app.configuration.zellijActions.keys.sorted()
            ) { draft[item.gesture] = $0 }
        }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { ActivityView(items: [$0.url]) }
    }

    private var form: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Id") { Text(draft.id).font(.body.monospaced()) }
            }
            Section {
                ForEach(MoshammerConfig.Gesture.allCases, id: \.self) { gesture in
                    Button {
                        editing = Editing(gesture: gesture)
                    } label: {
                        ActionSummaryRow(
                            title: gesture.title, action: draft[gesture],
                            hasProblem: issues.contains { $0.path.hasPrefix("\(mapPath).\(gesture.rawValue)") })
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if draft[gesture] != nil {
                            Button("Clear", role: .destructive) { draft[gesture] = nil }
                        }
                    }
                }
            } header: {
                Text("Gestures on the terminal")
            } footer: {
                Text(
                    "Always there, whatever you choose: dragging up or down scrolls, pinching changes the text size, a tap on a link opens it, and a tap without an action brings up the keyboard. With a double-tap action, single taps react a third of a second later."
                )
            }
            Section {
                Button {
                    export = ExportFile.make(.gestureMap(mapID), from: app.configuration)
                } label: {
                    Label("Export saved version…", systemImage: "square.and.arrow.up")
                }
            }
            ProblemsSection(issues: issues)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let map = app.configuration.gestureMap(id: mapID) {
            draft = map
            original = map
        }
    }

    private func save() {
        var map = draft
        map.name = map.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if map.name.isEmpty { map.name = map.id }
        var new = app.configuration
        guard let index = new.gestureMaps.firstIndex(where: { $0.id == mapID }) else { return }
        new.gestureMaps[index] = map
        issues = new.blockingErrors
        guard issues.isEmpty else { return }
        app.apply(new) { saved in
            if saved {
                original = map
                draft = map
                dismiss()
            }
        }
    }
}
#endif
