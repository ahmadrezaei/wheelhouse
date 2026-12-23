import Foundation
import WheelhouseKit

/// "Compare with…" from a resource list or detail. Those views are shared with iOS and cannot reach the workspace, so the app
/// hands it over once at launch.
@MainActor
enum SpyglassOpener {
    static weak var workspace: WorkspaceController?

    static let kinds: Set<String> = ["Deployment", "StatefulSet", "DaemonSet", "CronJob"]

    static func offers(_ ref: ResourceRef) -> Bool { kinds.contains(ref.kind.kind) && ["apps", "batch"].contains(ref.kind.group) }

    /// The comparison that starts from one object: this side filled in, the other to be chosen.
    static func scope(for ref: ResourceRef) -> SpyglassScope {
        SpyglassScope(left: ref.clusterID, right: nil, leftNamespace: ref.namespace, rightNamespace: ref.namespace, object: ref)
    }

    static func open(_ ref: ResourceRef) { workspace?.activeModel?.openInNewTab(.spyglass(scope(for: ref))) }

    static func rowActions(for ref: ResourceRef) -> [KubeRowAction] {
        guard offers(ref) else { return [] }
        return [KubeRowAction(title: "Compare with…", symbol: "rectangle.split.2x1") { open(ref) }]
    }
}

extension PaneDestinationPusher {
    /// Replaces the pane's top screen, so what a restored workspace reopens is what is on screen now.
    @MainActor func replaceTop(with destination: WorkspaceDestination, in workspace: WorkspaceController) {
        guard let model = workspace.allModels.first(where: { $0.pane(paneID) != nil }) else { return }
        let paneID = paneID
        model.mutate { state in
            state.updatePane(paneID) { pane in
                guard !pane.stack.isEmpty else { return }
                pane.stack[pane.stack.count - 1] = destination
                if let cluster = destination.clusterID { pane.context.clusterID = cluster }
            }
        }
    }
}
