#if canImport(UIKit)
import SwiftUI

@main
struct MoshammerMain: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Home (profiles and live sessions) or the terminal of the active session, under the app
/// lock's cover.
struct RootView: View {
    @StateObject private var app = AppModel()

    var body: some View {
        ZStack {
            RootContent(app: app, manager: app.sessions)
                // Walking mode (ADR 0023) covers home and terminal alike.
                .modifier(WalkingCover(app: app, presenter: app.walking))
            // The lock's own window covers everything, sheets included. This copy is there
            // from the very first frame, before that window exists.
            LockOverlay(lock: app.lock)
        }
        .onAppear { app.lock.rootViewAppeared() }
    }
}

private struct RootContent: View {
    @ObservedObject var app: AppModel
    @ObservedObject var manager: SessionManager

    var body: some View {
        if manager.isTerminalShown, let session = manager.active {
            TerminalScreen(app: app, manager: manager, session: session)
        } else {
            switch app.configState {
            case .loading:
                ProgressView()
            case .failed(let failure):
                ConfigErrorView(app: app, failure: failure)
            case .restorePrompt(let prompt):
                ConfigRestoreView(app: app, prompt: prompt)
            case .ready:
                if app.setupPending, !app.isReadOnly {
                    FirstLaunchSetupView(app: app)
                } else {
                    HomeView(app: app, manager: manager)
                }
            }
        }
    }
}

private struct LockOverlay: View {
    @ObservedObject var lock: AppLockController

    var body: some View {
        if lock.isCovered {
            LockCoverView(lock: lock)
        }
    }
}
#endif
