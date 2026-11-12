#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// The key bar as the terminal shows it: the real `KeyBarView`, fed with the draft. Keys do
/// nothing here; the page button works, so every page can be looked at.
struct KeyBarPreview: UIViewRepresentable {
    let keyBar: KeyBar
    let zellijActions: [String: Action]

    static let height = KeyBarView.contentHeight(compact: false)

    private var model: KeyBarModel {
        var ignored: [ConfigIssue] = []
        return KeyBarModel(keyBar: keyBar, zellijActions: zellijActions, issues: &ignored)
    }

    func makeUIView(context: Context) -> KeyBarView {
        let view = KeyBarView()
        view.hapticsEnabled = false
        view.clipsToBounds = true
        view.configure(model)
        return view
    }

    func updateUIView(_ view: KeyBarView, context: Context) {
        view.configure(model)
    }
}
#endif
