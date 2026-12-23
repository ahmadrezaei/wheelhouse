import SwiftUI
import WheelhouseKit

/// Drydock: what to look at before an upgrade or an outage (M15): the upgrade check, certificate expiry and volume usage. The
/// loaders and rules live in Kit (`WheelhouseKit/Drydock`); this folder is the UI, the per-cluster results and the notifications.

enum DrydockFeature: WheelhouseFeature {
    static var id: FeatureID { .drydock }
    static var title: String { "Drydock" }
    static func handles(_ destination: WorkspaceDestination) -> Bool {
        if case .drydock = destination { return true }
        return false
    }

    /// The whole Operations group of the sidebar, including the rows that other features render.
    static var sidebarNodes: [SidebarNodeTemplate] {
        [
            SidebarNodeTemplate(id: "drydock.logbook", title: "What Changed", symbol: "clock.arrow.circlepath") { .logbook(LogbookScope(clusterID: $0)) },
            SidebarNodeTemplate(id: "drydock.upgrade", title: "Upgrade Check", symbol: "arrow.up.circle") { .drydock(DrydockScope(clusterID: $0, section: .upgrade)) },
            SidebarNodeTemplate(id: "drydock.certificates", title: "Certificates", symbol: "checkmark.seal") { .drydock(DrydockScope(clusterID: $0, section: .certificates)) },
            SidebarNodeTemplate(id: "drydock.volumes", title: "Volume Usage", symbol: "internaldrive") { .drydock(DrydockScope(clusterID: $0, section: .volumes)) },
            SidebarNodeTemplate(id: "drydock.compare", title: "Compare Clusters", symbol: "rectangle.split.2x1") { .spyglass(SpyglassScope(left: $0)) },
        ]
    }

    @MainActor @ViewBuilder static func makeView(for destination: WorkspaceDestination) -> some View {
        if case .drydock(let scope) = destination { DrydockRootView(scope: scope) }
    }
}
