import SwiftUI
import WheelhouseKit

/// Logbook, "What Changed" (M15 section 3): one newest-first list of the rollouts, releases, syncs, edits, events, node changes and
/// restarts of a cluster, with the likely cause of a problem marked. The merging and the causes live in Kit (`WheelhouseKit/Logbook`).
enum LogbookFeature: WheelhouseFeature {
    static var id: FeatureID { .logbook }
    static var title: String { "What Changed" }
    static func handles(_ destination: WorkspaceDestination) -> Bool {
        if case .logbook = destination { return true }
        return false
    }

    @MainActor @ViewBuilder static func makeView(for destination: WorkspaceDestination) -> some View {
        if case .logbook(let scope) = destination { LogbookRootView(scope: scope) }
    }
}
