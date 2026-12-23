import Foundation
import WheelhouseDesktop
import WheelhouseKit
import WheelhouseUI

/// The two change requests that are more than one API call: a Helm rollback (Chart Room's path) and a GitOps sync (Tides' path).
extension MacBeaconChanges {
    /// How many object names the sheet lists before it only counts.
    private static let listLimit = 12

    // MARK: Helm rollback

    /// Reviews natively, as Chart Room does: both revisions are read, compared, and helm is later granted exactly the objects in them.
    static func rollback(release name: String, namespace: String, revision: Int?, cluster: ClusterConfig, client: BeaconClientRef,
                         kube: any KubeClientProtocol, helm makeRunner: HelmFactory) async throws -> Operation {
        guard let summary = try await HelmReleaseCatalog.release(named: name, namespace: namespace, client: kube) else {
            throw NotPossible("No Helm release \(name) exists in \(namespace).")
        }
        let now = summary.current
        if now.status.isPending { throw NotPossible("Another Helm operation on \(name) is in progress (\(now.status.rawValue)).") }
        guard let target = summary.history.first(where: { revision == nil ? $0.revision < now.revision : $0.revision == revision }) else {
            throw NotPossible(revision.map { "Revision \($0) of \(name) is not stored." } ?? "\(name) has no earlier revision to roll back to.")
        }
        if target.revision == now.revision { throw NotPossible("\(name) is already at revision \(now.revision).") }
        let reader = HelmReleaseReader(client: kube, cluster: cluster.id)
        let old = try await reader.read(now), next = try await reader.read(target)
        let runner = try await makeRunner()
        let op = HelmOperation.rollback(release: name, namespace: namespace, revision: target.revision)
        let plan = HelmGrantPlan.build(.init(operation: op, next: next, current: old, discovery: try? await kube.discovery()))

        let comparison = HelmComparison.compare(old: old, new: next)
        var facts: [ConfirmRequest.Fact] = [
            .init("Revision", "\(now.revision) → \(target.revision)"),
            .init("Chart", "\(old.chart.metadata.name) \(old.chart.metadata.version) → \(next.chart.metadata.version)"),
        ]
        func list(_ label: String, _ change: HelmComparison.Change) {
            let ids = comparison.objects.filter { $0.change == change }.map(\.id)
            guard !ids.isEmpty else { return }
            let more = ids.count > listLimit ? "\nand \(ids.count - listLimit) more" : ""
            facts.append(.init(label, ids.prefix(listLimit).joined(separator: "\n") + more))
        }
        list("Changes", .changed)
        list("Creates", .added)
        list("Deletes", .removed)
        if !plan.hooks.isEmpty { facts.append(.init("Hooks that will run", plan.hooks.map(\.name).joined(separator: ", "))) }
        for warning in plan.warnings { facts.append(.init("Warning", warning)) }

        let restored = target.revision, clusterID = cluster.id, origin = ChangeOrigin.beacon(client: client.id)
        return Operation(facts: facts, summary: "Roll \(name) in \(namespace) back to revision \(restored).", apply: {
            // The review is only true for the revision it compared with.
            guard let live = try await HelmReleaseCatalog.release(named: name, namespace: namespace, client: kube)?.current,
                  live.revision == now.revision, !live.status.isPending else {
                throw NotPossible("\(name) changed after this request was reviewed. Ask again.")
            }
            if case .refuse(let reason) = MutationPolicy.decide(.mutation(dryRun: false), cluster: cluster, origin: origin) { throw NotPossible(reason) }
            let output = HelmOutputTail()
            // Without --wait: helm returns once the objects are written, so the client is not left waiting for pods.
            let exit = try await runner.apply(op, plan: plan, cluster: clusterID, valuesYAML: "", options: HelmApplyOptions(wait: false), output: { output.append($0) })
            guard exit.succeeded else { throw NotPossible("helm could not roll back \(name). \(output.text)") }
            NotificationCenter.default.post(name: HelmFlowModel.didChangeRelease, object: nil, userInfo: ["cluster": clusterID])
            return ["rolled_back": .string("\(namespace)/\(name)"), "restored_revision": .int(restored),
                    "note": "The objects were written. Pods may still be starting."]
        })
    }

    // MARK: GitOps sync

    /// An Argo CD sync to the target revision (never with prune), or a Flux reconcile.
    static func sync(controller: String, kind: String, name: String, namespace: String, kube: any KubeClientProtocol) async throws -> Operation {
        let detection = GitOpsDetection.detect(try await kube.discovery())
        let kinds = controller == "argocd" ? [detection.applications].compactMap { $0 }
                                           : [detection.kustomizations, detection.helmReleases].compactMap { $0 } + detection.fluxSources
        guard !kinds.isEmpty else { throw NotPossible("\(controller == "argocd" ? "Argo CD" : "Flux") is not installed in this cluster.") }
        guard let found = kinds.first(where: { $0.kind.lowercased() == kind.lowercased() }) else {
            throw NotPossible("\(kind) cannot be synced. Use one of: \(kinds.map(\.kind).joined(separator: ", ")).")
        }
        let load: @MainActor @Sendable () async throws -> GitOpsActionPlan = {
            guard let app = GitOpsApp(raw: try await kube.getRaw(found, name: name, namespace: namespace), kind: found) else { throw NotPossible("\(name) could not be read.") }
            if app.flavor == .argoApplication {
                // An operation carries its own options: without the application's, Argo CD would sync without them.
                return try GitOpsPlanner.plan(.argoSync, app: app, detection: detection, sync: ArgoSyncRequest(syncOptions: ArgoView(raw: app.raw).syncOptions))
            }
            if app.suspended { throw NotPossible("\(name) is suspended. Resume it in Wheelhouse first.") }
            return try GitOpsPlanner.plan(.fluxReconcile, app: app, detection: detection)
        }
        let plan = try await load()
        return Operation(facts: plan.facts.map { ConfirmRequest.Fact($0.label, $0.value) }, summary: plan.message, dryRun: {
            try await plan.dryRun(client: kube)
            return "The server accepted the patch."
        }, apply: {
            // Planned again from the live object: a sync may have started, or the application may have been suspended.
            try await load().execute(client: kube, detection: detection)
            return ["requested": .string("\(found.kind)/\(name)"), "note": "The controller was asked to sync. Use gitops_status to follow it."]
        })
    }
}

/// The end of helm's output, for an error message.
private final class HelmOutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    func append(_ chunk: String) { lock.withLock { buffer = String((buffer + chunk).suffix(400)) } }
    var text: String { lock.withLock { buffer.trimmingCharacters(in: .whitespacesAndNewlines) } }
}
