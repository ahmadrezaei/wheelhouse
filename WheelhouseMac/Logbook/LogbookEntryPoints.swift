import WheelhouseKit

/// "What Changed" on a workload's detail and row menu.
enum LogbookEntryPoints {
    static let title = "What Changed"
    static let symbol = "clock.arrow.circlepath"

    static func supports(_ kind: ResourceKind) -> Bool {
        [.deployment, .statefulSet, .daemonSet, .cronJob, .job].contains(kind)
    }

    static func destination(for ref: ResourceRef) -> WorkspaceDestination {
        .logbook(LogbookScope(clusterID: ref.clusterID, namespace: ref.namespace, object: ref))
    }

    /// The row menu item; none for other kinds and outside a workspace pane.
    @MainActor static func rowActions(for ref: ResourceRef, pusher: PaneDestinationPusher?) -> [KubeRowAction] {
        guard supports(ref.kind), let pusher else { return [] }
        return [KubeRowAction(title: title, symbol: symbol) { pusher.push(destination(for: ref)) }]
    }
}
