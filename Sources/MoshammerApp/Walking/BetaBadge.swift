#if canImport(UIKit)
import SwiftUI

/// Marks walking mode as unfinished (home screen, session drawer, Settings, start screen):
/// it is still changing between builds. Remove it when walking mode is settled.
struct BetaBadge: View {
    var body: some View {
        Text("Beta")
            .font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.orange.opacity(0.2), in: Capsule())
            .accessibilityLabel("Beta")
    }
}
#endif
