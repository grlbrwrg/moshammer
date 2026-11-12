#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// The reusable action editor: the sections of a form that edit one `ActionDraft`. Key bar
/// buttons, gestures, scroll keys, `[zellij_actions]` and sequence steps all use it.
///
/// It edits the draft only; the caller turns it into an `Action` and saves. What the draft
/// cannot express wrongly it does not check: an empty text or an unknown key is reported by
/// the config validation when the editor saves.
struct ActionEditor: View {
    @Binding var draft: ActionDraft
    /// `ActionDraft.Kind.inputOnly` for `[zellij_actions]`, `.keyBarButton` for a key bar
    /// button (the only place for the arrow pad), `.general` elsewhere.
    var allowedKinds = ActionDraft.Kind.general
    /// The names in `[zellij_actions]`.
    var zellijNames: [String] = []

    var body: some View {
        Section {
            Picker("Does", selection: $draft.kind) {
                ForEach(kinds, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Action")
        } footer: {
            Text(explanation)
        }
        switch draft.kind {
        case .key: keySection
        case .text: textSection
        case .sequence: sequenceSection
        case .modifier:
            Section {
                Picker("Modifier", selection: $draft.modifier) {
                    Text("Ctrl").tag(StickyModifier.ctrl)
                    Text("Alt").tag(StickyModifier.alt)
                }
                .pickerStyle(.segmented)
            }
        case .switchSession: sessionSection
        case .zellij: zellijSection
        case .paste, .voice, .voiceLanguageToggle, .openSessionPicker, .openMenu, .dpad: EmptyView()
        }
    }

    /// The allowed kinds, plus the draft's own if it is not among them (shown, so that the
    /// picker has a selection; validation rejects it on save).
    private var kinds: [ActionDraft.Kind] {
        allowedKinds.contains(draft.kind) ? allowedKinds : allowedKinds + [draft.kind]
    }

    private var explanation: String {
        switch draft.kind {
        case .key: "Sends one key, with modifiers if you like."
        case .text: "Types the text."
        case .sequence: "Runs several actions one after the other."
        case .modifier: "Tap: applies to the next key. Double tap: stays on until tapped again."
        case .paste: "Pastes the clipboard (asks first for several lines, if the host says so)."
        case .voice: "Starts voice input."
        case .voiceLanguageToggle: "Switches voice input between German and English."
        case .switchSession: "Shows another live session."
        case .openSessionPicker: "Opens the list of live sessions."
        case .openMenu:
            "Opens the terminal's ⋯ menu. Needed when the menu's button is hidden (Settings › Menus); works with a visible button too."
        case .zellij: "Runs a named entry of the Zellij actions table (Settings › Zellij actions)."
        case .dpad:
            "Tap: shows the four arrow keys in a small pad above the bar, until tapped again. Or press, slide up onto an arrow and let go. The arrows repeat while held and work with Ctrl and Alt."
        }
    }

    // MARK: Key

    private var isNamedKey: Binding<Bool> {
        Binding(
            get: { draft.usesNamedKey },
            set: { named in
                guard named != draft.usesNamedKey else { return }
                draft.key = named ? "esc" : "a"
            })
    }

    /// A text field that keeps exactly one character: the last one typed.
    private var character: Binding<String> {
        Binding(
            get: { draft.usesNamedKey ? "" : draft.key },
            set: { typed in
                if let last = typed.last { draft.key = String(last) }
            })
    }

    @ViewBuilder private var keySection: some View {
        Section {
            Picker("Key", selection: isNamedKey) {
                Text("Named key").tag(true)
                Text("Character").tag(false)
            }
            .pickerStyle(.segmented)
            if draft.usesNamedKey {
                Picker("Named key", selection: $draft.key) {
                    ForEach(KeyChord.namedKeys, id: \.self) { name in
                        Text(KeyChord.keyDisplayName(name)).tag(name)
                    }
                }
            } else {
                LabeledContent("Character") {
                    TextField("a", text: character)
                        .multilineTextAlignment(.trailing)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(maxWidth: 80)
                }
            }
            Toggle("Ctrl", isOn: $draft.ctrl)
            Toggle("Alt", isOn: $draft.alt)
            Toggle("Shift", isOn: $draft.shift)
        } footer: {
            Text("Sends \(KeyChord(draft.key, ctrl: draft.ctrl, alt: draft.alt, shift: draft.shift).displayName).")
        }
    }

    // MARK: Text

    private var textSection: some View {
        Section {
            TextField("Text to type", text: $draft.text, axis: .vertical)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(1...6)
            Toggle("Press Enter after", isOn: $draft.enter)
        } footer: {
            Text("Control characters are written as escapes: \\e = Esc, \\n = line feed, \\r = return, \\t = tab, \\x03 = any byte below 0x80, \\\\ = a backslash. Example: \\e[A is the Up key.")
        }
    }

    // MARK: Sequence

    /// A binding to one step that stays harmless when the step was removed meanwhile.
    private func step(_ index: Int) -> Binding<ActionDraft> {
        Binding(
            get: { draft.steps.indices.contains(index) ? draft.steps[index] : ActionDraft() },
            set: { if draft.steps.indices.contains(index) { draft.steps[index] = $0 } })
    }

    @ViewBuilder private var sequenceSection: some View {
        Section {
            ForEach(Array(draft.steps.enumerated()), id: \.offset) { index, item in
                NavigationLink {
                    ActionStepEditor(
                        title: "Step \(index + 1)", draft: step(index),
                        allowedKinds: ActionDraft.Kind.steps(of: allowedKinds),
                        zellijNames: zellijNames)
                } label: {
                    HStack {
                        Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                        Text(item.action.summary).lineLimit(2)
                    }
                }
            }
            .onMove { draft.steps.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { draft.steps.remove(atOffsets: $0) }
            Button {
                draft.steps.append(ActionDraft(kind: .key))
            } label: {
                Label("Add step", systemImage: "plus")
            }
        } header: {
            Text("Steps, in order")
        } footer: {
            Text("Swipe a step to remove it; touch and hold to drag it to another place.")
        }
        Section {
            Stepper(value: $draft.delayMs, in: 0...5000, step: 10) {
                LabeledContent("Pause between steps", value: draft.delayMs == 0 ? "none" : "\(draft.delayMs) ms")
            }
        } footer: {
            Text("A pause helps programs that need a moment after a key, e.g. Zellij changing its mode. Up to 5000 ms.")
        }
    }

    // MARK: Session

    @ViewBuilder private var sessionSection: some View {
        Section {
            Picker("Session", selection: $draft.sessionChoice) {
                Text("Next").tag(ActionDraft.SessionChoice.next)
                Text("Previous").tag(ActionDraft.SessionChoice.previous)
                Text("Number").tag(ActionDraft.SessionChoice.index)
            }
            .pickerStyle(.segmented)
            if draft.sessionChoice == .index {
                Stepper(value: $draft.sessionIndex, in: 1...20) {
                    LabeledContent("Session number", value: "\(draft.sessionIndex)")
                }
            }
        } footer: {
            Text("Next and Previous wrap around. Numbers count the live sessions in the order they were opened.")
        }
    }

    // MARK: Zellij

    @ViewBuilder private var zellijSection: some View {
        Section {
            if zellijNames.isEmpty && draft.zellijName.isEmpty {
                Text("There are no Zellij actions yet. Add some under Settings › Zellij actions.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Zellij action", selection: $draft.zellijName) {
                    if draft.zellijName.isEmpty { Text("Choose…").tag("") }
                    ForEach(zellijNames, id: \.self) { Text($0).tag($0) }
                    if !draft.zellijName.isEmpty, !zellijNames.contains(draft.zellijName) {
                        Text("\(draft.zellijName) (missing)").tag(draft.zellijName)
                    }
                }
            }
        }
    }
}

/// One step of a sequence, pushed from the sequence's list.
struct ActionStepEditor: View {
    let title: String
    @Binding var draft: ActionDraft
    let allowedKinds: [ActionDraft.Kind]
    let zellijNames: [String]

    var body: some View {
        Form {
            ActionEditor(draft: $draft, allowedKinds: allowedKinds, zellijNames: zellijNames)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A sheet that edits one optional action (a gesture, a scroll key). "Done" hands the result
/// to the caller, which saves it with the rest of its draft.
struct ActionSheet: View {
    let title: String
    /// Offer "no action" (gestures).
    var allowsNone = false
    var allowedKinds = ActionDraft.Kind.general
    let zellijNames: [String]
    let onDone: (Action?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hasAction: Bool
    @State private var draft: ActionDraft

    init(
        title: String, action: Action?, allowsNone: Bool = false,
        allowedKinds: [ActionDraft.Kind] = ActionDraft.Kind.general, zellijNames: [String],
        onDone: @escaping (Action?) -> Void
    ) {
        self.title = title
        self.allowsNone = allowsNone
        self.allowedKinds = allowedKinds
        self.zellijNames = zellijNames
        self.onDone = onDone
        _hasAction = State(initialValue: action != nil || !allowsNone)
        _draft = State(initialValue: action.map(ActionDraft.init) ?? ActionDraft(kind: .key))
    }

    var body: some View {
        NavigationStack {
            Form {
                if allowsNone {
                    Section {
                        Toggle("Run an action", isOn: $hasAction)
                    }
                }
                if hasAction {
                    ActionEditor(draft: $draft, allowedKinds: allowedKinds, zellijNames: zellijNames)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onDone(hasAction ? draft.action : nil)
                        dismiss()
                    }
                }
            }
        }
    }
}
#endif
