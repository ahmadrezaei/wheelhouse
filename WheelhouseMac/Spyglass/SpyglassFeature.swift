import SwiftUI
import WheelhouseKit

/// Spyglass: two clusters (or two namespaces) side by side, read only. The comparison rules live in Kit
/// (`WheelhouseKit/Spyglass`); this folder is the pane.
enum SpyglassFeature: WheelhouseFeature {
    static var id: FeatureID { .spyglass }
    static var title: String { "Compare Clusters" }
    static func handles(_ destination: WorkspaceDestination) -> Bool {
        if case .spyglass = destination { return true }
        return false
    }

    @MainActor @ViewBuilder static func makeView(for destination: WorkspaceDestination) -> some View {
        if case .spyglass(let scope) = destination { SpyglassRootView(scope: scope) }
    }
}
