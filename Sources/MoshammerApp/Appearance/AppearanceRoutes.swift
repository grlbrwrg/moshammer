#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// The settings screens of M9, as values for the home screen's navigation stack
/// (`HomeRoute.appearance`). The profile editor pushes the same routes from its "Edit…" rows.
enum AppearanceRoute: Hashable {
    /// The list of key bars, gesture maps, themes or terminal menus.
    case list(Configuration.ItemKind)
    case keyBar(String)
    case gestureMap(String)
    case theme(String)
    /// The editor of one terminal menu (ADR 0018).
    case menu(String)
    case zellijActions
    case importExport
    /// Config sync with a host (ADR 0017).
    case configSync
    /// What a host added in the app starts with (ADR 0029).
    case newHosts

    /// The editor of one item.
    static func editor(_ kind: Configuration.ItemKind, id: String) -> AppearanceRoute {
        switch kind {
        case .keyBar: .keyBar(id)
        case .gestureMap: .gestureMap(id)
        case .theme: .theme(id)
        case .menu: .menu(id)
        }
    }
}

struct AppearanceDestination: View {
    @ObservedObject var app: AppModel
    let route: AppearanceRoute

    var body: some View {
        switch route {
        case .list(let kind): ItemListView(app: app, kind: kind)
        case .keyBar(let id): KeyBarEditorView(app: app, keyBarID: id)
        case .gestureMap(let id): GestureMapEditorView(app: app, mapID: id)
        case .theme(let id): ThemeEditorView(app: app, themeID: id)
        case .menu(let id): MenuEditorView(app: app, menuID: id)
        case .zellijActions: ZellijActionsView(app: app)
        case .importExport: ImportExportView(app: app)
        case .configSync: ConfigSyncView(app: app)
        case .newHosts: NewHostsView(app: app)
        }
    }
}
#endif
