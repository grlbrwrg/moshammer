#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// Edits one theme: font, text size, and the colours, with a live preview drawn by the
/// terminal's renderer. Saving applies the theme to the live sessions that use it.
///
/// In the terminal's "Appearance…" sheet the save is handed to `onSave` instead, so the sheet
/// can close first (the save's alerts belong to the screen below).
struct ThemeEditorView: View {
    @ObservedObject var app: AppModel
    let themeID: String
    var onSave: ((Theme) -> Void)?

    /// What "Own selection colour" starts with.
    static let defaultSelection = "#3a6ea5"
    static let paletteNames = [
        "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
        "Bright black", "Bright red", "Bright green", "Bright yellow", "Bright blue", "Bright magenta",
        "Bright cyan", "Bright white",
    ]

    @Environment(\.dismiss) private var dismiss
    @State private var draft = Presets.dracula
    @State private var original: Theme?
    @State private var loaded = false
    @State private var issues: [ConfigIssue] = []
    @State private var export: ExportFile?

    private var isDirty: Bool { original != nil && draft != original }

    var body: some View {
        Group {
            if loaded, original == nil {
                MissingItemView(noun: "theme")
            } else {
                form
            }
        }
        .navigationTitle(draft.name.isEmpty ? "Theme" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(!isDirty)
            }
        }
        .unsavedChangesGuard(isDirty && onSave == nil)
        // In the terminal's sheet a swipe down must not throw the edit away.
        .interactiveDismissDisabled(isDirty && onSave != nil)
        .onAppear { load() }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { ActivityView(items: [$0.url]) }
    }

    private var fontFamily: Binding<String> {
        Binding(
            get: { FontCatalog.canonicalName(draft.fontFamily) },
            set: { draft.fontFamily = $0 })
    }

    private var form: some View {
        Form {
            Section {
                ThemePreview(theme: draft)
                    .listRowInsets(EdgeInsets())
            } header: {
                Text("Preview")
            } footer: {
                Text("Drawn by the terminal's renderer: what you see is what a session shows.")
            }

            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Id") { Text(draft.id).font(.body.monospaced()) }
            }

            Section {
                Picker("Font", selection: fontFamily) {
                    ForEach(FontCatalog.familyNames, id: \.self) { family in
                        Text(FontCatalog.displayName(family)).tag(family)
                    }
                    if !FontCatalog.isKnown(draft.fontFamily) {
                        Text("\(draft.fontFamily) (from config.toml)").tag(draft.fontFamily)
                    }
                }
                Stepper(value: $draft.fontSize, in: Theme.fontSizeRange, step: FontSizing.step) {
                    LabeledContent("Text size", value: FontSizing.label(draft.fontSize))
                }
            } header: {
                Text("Font")
            } footer: {
                Text("JetBrains Mono, IBM Plex Mono and Source Code Pro come with the app. In a session, pinch with two fingers to try a size; the options menu can save it to the theme.")
            }

            Section("Colours") {
                ColorRow(title: "Text", hex: $draft.foreground)
                ColorRow(title: "Background", hex: $draft.background)
                ColorRow(title: "Cursor", hex: $draft.cursor)
                // Optional (`selection`): without it the app picks a blue for the background.
                Toggle(
                    "Own selection colour",
                    isOn: Binding(
                        get: { draft.selection != nil },
                        set: { draft.selection = $0 ? (draft.selection ?? Self.defaultSelection) : nil }))
                if draft.selection != nil {
                    ColorRow(
                        title: "Selection",
                        hex: Binding(get: { draft.selection ?? Self.defaultSelection }, set: { draft.selection = $0 }))
                }
            }

            Section {
                ForEach(0..<16, id: \.self) { index in
                    if draft.palette.indices.contains(index) {
                        ColorRow(title: Self.paletteNames[index], hex: $draft.palette[index])
                    }
                }
            } header: {
                Text("The 16 ANSI colours")
            } footer: {
                if draft.palette.count != 16 {
                    Text("This theme has \(draft.palette.count) palette colours in config.toml; it needs 16. Use “Take colours from” below to start from a complete palette.")
                        .foregroundStyle(Color.warningText)
                }
            }

            Section {
                Menu {
                    ForEach(Presets.themePresets) { preset in
                        Button(preset.name) {
                            draft.foreground = preset.foreground
                            draft.background = preset.background
                            draft.cursor = preset.cursor
                            draft.selection = preset.selection
                            draft.palette = preset.palette
                        }
                    }
                } label: {
                    Label("Take colours from…", systemImage: "paintpalette")
                }
                if onSave == nil {
                    Button {
                        export = ExportFile.make(.theme(themeID), from: app.configuration)
                    } label: {
                        Label("Export saved version…", systemImage: "square.and.arrow.up")
                    }
                }
            } footer: {
                Text("Taking colours keeps the name, font and text size.")
            }

            ProblemsSection(issues: issues)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let theme = app.configuration.theme(id: themeID) else { return }
        original = theme
        draft = theme
    }

    private func save() {
        var theme = draft
        theme.name = theme.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if theme.name.isEmpty { theme.name = theme.id }
        var new = app.configuration
        guard let index = new.themes.firstIndex(where: { $0.id == themeID }) else { return }
        new.themes[index] = theme
        issues = new.blockingErrors
        guard issues.isEmpty else { return }
        if let onSave {
            onSave(theme)
            return
        }
        app.saveTheme(theme) { saved in
            if saved {
                original = theme
                draft = theme
                dismiss()
            }
        }
    }
}

/// One colour: the system colour picker and a hex field, kept in step. The field accepts
/// `#rrggbb`, `rrggbb` and `#rgb`; anything else is marked and left out of the theme until it
/// is a colour.
struct ColorRow: View {
    let title: String
    @Binding var hex: String

    @State private var text = ""
    @FocusState private var focused: Bool

    private var isValid: Bool { RGBColor(lenientHex: text) != nil }

    private var color: Binding<Color> {
        Binding(
            get: {
                guard let rgb = RGBColor(hex: hex) else { return .gray }
                return Color(.sRGB, red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
            },
            set: { picked in
                let new = Self.hexString(of: picked)
                if new != hex {
                    hex = new
                    text = new
                }
            })
    }

    var body: some View {
        HStack(spacing: 12) {
            ColorPicker(title, selection: color, supportsOpacity: false)
            TextField("#rrggbb", text: $text)
                .font(.callout.monospaced())
                .foregroundStyle(isValid ? Color.primary : Color.errorText)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .frame(width: 92)
                .focused($focused)
                .onChange(of: text) {
                    if let rgb = RGBColor(lenientHex: text), rgb.hexString != hex { hex = rgb.hexString }
                }
                .onChange(of: focused) {
                    // Leaving the field: show the canonical form of what is stored.
                    if !focused { text = hex }
                }
                .onSubmit { text = hex }
                .accessibilityLabel("\(title), hex colour")
        }
        .onAppear { text = hex }
        .onChange(of: hex) {
            if !focused, text != hex { text = hex }
        }
    }

    /// The picked colour as `#rrggbb` in sRGB, clamped (the picker can return wide-gamut
    /// colours).
    static func hexString(of color: Color) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
        return RGBColor(red: byte(red), green: byte(green), blue: byte(blue)).hexString
    }
}
#endif
