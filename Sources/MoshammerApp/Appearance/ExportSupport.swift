#if canImport(UIKit)
import MoshammerConfig
import SwiftUI
import UIKit

/// An export written to a temporary `.toml` file, ready for the share sheet.
struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL

    private static var folder: URL {
        FileManager.default.temporaryDirectory.appending(path: "export", directoryHint: .isDirectory)
    }

    /// Removes the export folder. Called when the share sheet is gone (it has copied or
    /// sent the file by then) and at launch, so an export (host names and user names, in
    /// "Everything") does not stay in `tmp` until iOS happens to clear it.
    static func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Writes `item` to `tmp/export/<file name>`; `nil` when the item does not exist or the
    /// file cannot be written. The folder is emptied first, so exports do not pile up.
    static func make(_ item: ExportItem, from configuration: Configuration) -> ExportFile? {
        guard let text = item.text(in: configuration) else { return nil }
        let files = FileManager.default
        let folder = Self.folder
        try? files.removeItem(at: folder)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: item.fileName)
            try Data(text.utf8).write(to: url, options: .atomic)
            return ExportFile(url: url)
        } catch {
            return nil
        }
    }
}

/// The system share sheet (AirDrop, Save to Files, Mail, …).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
