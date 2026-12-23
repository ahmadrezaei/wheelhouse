import Testing
import Foundation
@testable import WheelhouseKit

private let now = Date(timeIntervalSince1970: 1_790_000_000)

private func at(_ minutesAgo: Double) -> String { now.addingTimeInterval(-minutesAgo * 60).formatted(.iso8601) }
private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

/// Built at run time so no credential-shaped literal sits in the sources.
private let secretValue = ["hunter", "2", "-", "very", "secret"].joined()

private func owner(_ kind: String, _ name: String) -> JSONValue { [["kind": .string(kind), "name": .string(name), "controller": true]] }

private func template(_ image: String) -> JSONValue {
    ["spec": ["containers": [["name": "web", "image": .string(image), "env": [["name": "DB_PASSWORD", "value": .string(secretValue)]]]],
              "volumes": [["name": "c", "configMap": ["name": "web-config"]]]]]
}

private func replicaSet(_ name: String, revision: Int, image: String, minutesAgo: Double) -> JSONValue {
    ["metadata": ["name": .string(name), "namespace": "apps", "creationTimestamp": .string(at(minutesAgo)), "ownerReferences": owner("Deployment", "web"),
                  "annotations": ["deployment.kubernetes.io/revision": .string(String(revision)), "kubernetes.io/change-cause": .string(secretValue)]],
     "spec": ["template": template(image)]]
}

private let deployment: JSONValue = [
    "metadata": ["name": "web", "namespace": "apps", "labels": ["app.kubernetes.io/instance": "shop"],
                 "managedFields": [
                    ["manager": "kubectl-edit", "time": .string(at(50)), "fieldsV1": ["f:spec": [:]]],
                    ["manager": "kube-controller-manager", "time": .string(at(1)), "fieldsV1": ["f:metadata": [:]]],
                    ["manager": "some-operator", "time": .string(at(2)), "subresource": "status", "fieldsV1": ["f:status": [:]]],
                 ]],
    "spec": ["template": template("nginx:1.26")],
]

private func pod(_ name: String, finished: Double? = nil) -> JSONValue {
    var status: [String: JSONValue] = ["name": "web", "restartCount": .int(finished == nil ? 0 : 4)]
    if let finished {
        status["lastState"] = ["terminated": ["exitCode": 137, "reason": "OOMKilled", "finishedAt": .string(at(finished))]]
        status["state"] = ["waiting": ["reason": "CrashLoopBackOff"]]
    }
    return ["metadata": ["name": .string(name), "namespace": "apps", "ownerReferences": owner("ReplicaSet", "web-bbb")],
            "spec": ["nodeName": "node-1"], "status": ["containerStatuses": [.object(status)]]]
}

private func event(_ name: String, object: String, reason: String = "BackOff", count: Int = 1, minutesAgo: Double, message: String = "Back-off") -> JSONValue {
    ["metadata": ["name": .string(name), "namespace": "apps"],
     "involvedObject": ["apiVersion": "v1", "kind": "Pod", "name": .string(object), "namespace": "apps"],
     "reason": .string(reason), "type": "Warning", "count": .int(count), "message": .string(message),
     "firstTimestamp": .string(at(minutesAgo + 3)), "lastTimestamp": .string(at(minutesAgo))]
}

private func topology(pods: [JSONValue] = [pod("web-bbb-1")]) -> LogbookTopology {
    var t = LogbookTopology()
    t.add(replicaSets: [replicaSet("web-bbb", revision: 2, image: "nginx:1.26", minutesAgo: 20)])
    t.add(workloads: [deployment], kind: "Deployment")
    t.add(pods: pods)
    return t
}

private func decode(_ events: [JSONValue]) -> [KubeEvent] { events.compactMap { try? $0.decode(KubeEvent.self) } }

private func change(_ id: String, _ minutesAgo: Double, kind: LogbookKind = .configEdit, object: LogbookObject, workload: LogbookWorkloadKey? = nil,
                    node: String? = nil) -> LogbookEntry {
    LogbookEntry(id: id, time: ago(minutesAgo), kind: kind, object: object, title: id, source: "test", isChange: true, workload: workload, node: node)
}

private func warning(_ id: String, _ minutesAgo: Double, workload: LogbookWorkloadKey? = LogbookWorkloadKey(kind: "Deployment", namespace: "apps", name: "web"),
                     node: String? = nil) -> LogbookEntry {
    LogbookEntry(id: id, time: ago(minutesAgo), kind: .restart, severity: .warning, object: LogbookObject(.pod, namespace: "apps", name: "web-bbb-1"),
                 title: id, source: "test", workload: workload, node: node)
}

@Suite("Logbook")
struct LogbookTests {
    private let webKey = LogbookWorkloadKey(kind: "Deployment", namespace: "apps", name: "web")

    // MARK: Sources

    @Test func rolloutsNameTheRevisionAndTheImageChange() {
        let entries = LogbookSources.rollouts(replicaSets: [replicaSet("web-bbb", revision: 2, image: "nginx:1.26", minutesAgo: 20),
                                                            replicaSet("web-aaa", revision: 1, image: "nginx:1.25", minutesAgo: 600)],
                                              controllerRevisions: [])
        let newest = entries.first { $0.id == "rollout/apps/web-bbb" }
        #expect(newest?.title == "web rolled out revision 2")
        #expect(newest?.detail == "Images: web: nginx:1.25 → nginx:1.26.")
        #expect(newest?.workload == webKey)
        #expect(entries.first { $0.id == "rollout/apps/web-aaa" }?.detail == "Images: web nginx:1.25.")
        // No annotation content and no environment value.
        #expect(!entries.map { $0.title + $0.detail }.joined().contains(secretValue))
    }

    @Test func controllerRevisionsGiveStatefulSetRollouts() {
        let revision: JSONValue = ["metadata": ["name": "db-7", "namespace": "apps", "creationTimestamp": .string(at(5)), "ownerReferences": owner("StatefulSet", "db")],
                                   "revision": 7, "data": ["spec": ["template": template("postgres:17")]]]
        let entries = LogbookSources.rollouts(replicaSets: [], controllerRevisions: [revision])
        #expect(entries.map(\.title) == ["db rolled out revision 7"])
        #expect(entries.first?.object?.kind == "StatefulSet")
    }

    @Test func configEditsUseTheNewestWriteThatIsNotAControllersOwn() {
        let entries = LogbookSources.configEdits(LogbookSources.editRecords(in: [deployment]), kind: .deployment)
        #expect(entries.first?.title == "Deployment web last edited by kubectl-edit")
        #expect(entries.first?.time == ago(50))
    }

    @Test func statusOnlyWritesAndHelmRecordsAreSkipped() {
        let onlyStatus = ObjectEditRecord(name: "svc", namespace: "apps", edits: [FieldEdit(manager: "x", time: now, statusOnly: true)])
        let release = ObjectEditRecord(name: "sh.helm.release.v1.shop.v1", namespace: "apps", edits: [FieldEdit(manager: "helm", time: now)])
        #expect(LogbookSources.configEdits([onlyStatus, release], kind: .secret).isEmpty)
    }

    @Test func repeatedEventsAreFoldedWithACount() {
        let entries = LogbookSources.events(decode([event("a", object: "web-bbb-1", count: 3, minutesAgo: 10),
                                                    event("b", object: "web-bbb-1", count: 2, minutesAgo: 2)]), topology: topology())
        #expect(entries.count == 1)
        #expect(entries[0].count == 5)
        #expect(entries[0].time == ago(2))
        #expect(entries[0].since == ago(13))
        #expect(entries[0].workload == webKey)
        #expect(entries[0].node == "node-1")
    }

    @Test func aPodThatIsGoneIsPlacedByItsReplicaSetName() {
        #expect(topology(pods: []).workload(of: LogbookObject(.pod, namespace: "apps", name: "web-bbb-zzz")) == webKey)
        #expect(topology(pods: []).workload(of: LogbookObject(.pod, namespace: "other", name: "web-bbb-zzz")) == nil)
    }

    @Test func credentialsInEventTextAndURLsAreMasked() {
        let message = "pull https://user:\(secretValue)@registry.example.com/x failed, password=\(secretValue) and https://\(secretValue)@host/y\u{202E}"
        let entry = LogbookSources.events(decode([event("a", object: "web-bbb-1", minutesAgo: 1, message: message)]), topology: topology())[0]
        #expect(!entry.detail.contains(secretValue))
        #expect(!entry.detail.unicodeScalars.contains("\u{202E}"))
    }

    @Test func nodeTransitionsAndRestarts() {
        let node: JSONValue = ["metadata": ["name": "node-1"], "status": ["conditions": [["type": "Ready", "status": "False", "lastTransitionTime": .string(at(8)), "reason": "KubeletStopped"]]]]
        let nodes = LogbookSources.nodes([node])
        #expect(nodes.first?.title == "Node node-1 is not Ready")
        #expect(nodes.first?.severity == .warning)
        let restarts = LogbookSources.restarts(pods: [pod("web-bbb-1", finished: 4)], topology: topology())
        #expect(restarts.first?.title == "web-bbb-1 restarted (OOMKilled)")
        #expect(restarts.first?.detail == "Container web, exit code 137, 4 restarts. In a crash loop now.")
    }

    @Test func helmUsesTheRecordsCreationTime() {
        let revision = HelmRevisionSummary(name: "shop", namespace: "apps", revision: 2, status: .superseded, modifiedAt: now, storage: .secret,
                                           objectName: "sh.helm.release.v1.shop.v2")
        let listing = [HelmReleaseSummary(current: revision, history: [revision])]
        #expect(LogbookSources.helm(listing, created: ["apps/sh.helm.release.v1.shop.v2": ago(90)]).first?.time == ago(90))
        #expect(LogbookSources.helm(listing, created: [:]).first?.time == now)
    }

    @Test func gitOpsFailuresAndSyncs() {
        let kind = ResourceKind.custom(group: "argoproj.io", version: "v1alpha1", kind: "Application", plural: "applications", namespaced: true)
        let raw: JSONValue = ["metadata": ["name": "shop", "namespace": "argocd"], "status": [
            "history": [["id": 1, "revision": .string(String(repeating: "a", count: 40)), "deployedAt": .string(at(30))]],
            "operationState": ["phase": "Failed", "finishedAt": .string(at(3)), "message": .string("token=\(secretValue)")]]]
        let entries = LogbookSources.gitops([GitOpsApp(raw: raw, kind: kind)!])
        #expect(entries.map(\.title) == ["shop synced to aaaaaaa", "shop sync failed"])
        #expect(entries.last?.severity == .warning)
        #expect(!entries.map(\.detail).joined().contains(secretValue))
    }

    @Test func onlyChangesFromTheActivityLogAreListed() {
        func entry(_ verb: String, _ result: String = "ok", origin: ChangeOrigin = .ui, object: String? = "deployment/web", cluster: String = "c") -> ActivityEntry {
            ActivityEntry(time: now, cluster: cluster, origin: origin, verb: verb, object: object, result: result, commandLine: secretValue,
                          namespace: "apps")
        }
        let kept = LogbookSources.activity(
            [entry("Scale"), entry("patch", "forwarded", object: "apps/deployments/web"), entry("Upgrade", origin: .chartRoom, object: "release/shop"),
             entry("upgrade", "forwarded"), entry("get"), entry("list_resources", origin: .beacon(client: "x")), entry("prompts/get what_broke"),
             entry("Delete", "failed: nope"), entry("patch", "forwarded · dry-run"), entry("beacon.on"), entry("Scale", cluster: "other"),
             entry("Open Shell"), entry("Start Forwarding"), entry("Allow Connection"), entry("Forward"), entry("argoSync")],
            cluster: "c", topology: topology())
        #expect(kept.map(\.title).sorted() == ["Scale deployment/web", "Upgrade release/shop", "patch apps/deployments/web"])
        #expect(kept.allSatisfy { $0.isChange && !$0.title.contains(secretValue) && !$0.detail.contains(secretValue) })
        #expect(kept.first { $0.title == "Scale deployment/web" }?.workload == webKey)
    }

    // MARK: Namespaces and starts

    @Test func aChangeIsAttributedOnlyToTheNamespaceItRecorded() {
        func scaled(_ namespace: String?) -> LogbookEntry {
            let e = ActivityEntry(time: ago(8), cluster: "c", verb: "Scale", object: "deployment/web", result: "ok", namespace: namespace)
            // The load saw only "apps": nothing is inferred from that.
            return LogbookSources.activity([e], cluster: "c", topology: topology())[0]
        }
        #expect(scaled("apps").workload == webKey)
        #expect(LogbookTimeline.assemble([warning("w", 5), scaled("apps")], topology: topology()).first?.causeID == scaled("apps").id)
        #expect(scaled("staging").workload?.namespace == "staging")
        #expect(LogbookTimeline.assemble([warning("w", 5), scaled("staging")], topology: topology()).first?.causeID == nil)
        let unknown = scaled(nil)
        #expect(unknown.workload == nil && !unknown.isChange && unknown.object?.namespace == nil)
        #expect(LogbookTimeline.assemble([warning("w", 5), unknown], topology: topology()).first?.causeID == nil)
        // ConfigMaps resolve with their recorded namespace.
        let config = ActivityEntry(time: ago(8), cluster: "c", verb: "Apply Changes", object: "configmap/web-config", result: "ok", namespace: "apps")
        let entry = LogbookSources.activity([config], cluster: "c", topology: topology())[0]
        #expect(LogbookTimeline.assemble([warning("w", 5), entry], topology: topology()).first?.causeID == entry.id)
    }

    @Test func onlyAFinishedUploadCounts() {
        func entry(_ verb: String, _ result: String) -> ActivityEntry {
            ActivityEntry(time: now, cluster: "c", verb: verb, object: "pod/web-aaa-1", result: result, namespace: "apps")
        }
        // The confirmation is logged when the transfer starts; Cargo's own entry follows once the files are verified.
        let kept = LogbookSources.activity([entry("Upload", "ok"), entry("Uploaded files", "failed: no space left"),
                                            entry("Uploaded files", "ok: 2 files to /tmp")], cluster: "c", topology: topology())
        #expect(kept.map(\.title) == ["Uploaded files pod/web-aaa-1"])
        #expect(kept.first?.object?.namespace == "apps" && kept.first?.isChange == true)
    }

    @Test func aCustomKindKeepsItsNamespace() {
        func synced(_ namespace: String?) -> LogbookEntry {
            LogbookSources.activity([ActivityEntry(time: now, cluster: "c", verb: "Sync", object: "Widgetization/apps", result: "ok", namespace: namespace)],
                                    cluster: "c", topology: topology())[0]
        }
        #expect(synced("team-a").object?.namespace == "team-a" && synced("team-a").isChange)
        // Whether an unknown kind is namespaced can't be told, so without a namespace it is nobody's cause.
        #expect(synced(nil).object?.namespace == nil && !synced(nil).isChange)
    }

    @Test func anOldCrashLoopIsNotBlamedOnARecentChange() {
        let restarts = LogbookSources.restarts(pods: [pod("web-bbb-1", finished: 4)], topology: topology())
        let recent = change("rollout", 20, kind: .rollout, object: LogbookObject(.deployment, namespace: "apps", name: "web"), workload: webKey)
        #expect(LogbookTimeline.assemble(LogbookSources.startingRestarts(restarts, events: []) + [recent], topology: topology()).first?.causeID == nil)
        // The back-off event says since when: before the rollout, so still not the rollout.
        let old = decode([event("b", object: "web-bbb-1", minutesAgo: 90, message: "Back-off restarting failed container web in pod web-bbb-1")])
        let started = LogbookSources.startingRestarts(restarts, events: old)
        #expect(started[0].since == ago(93))
        #expect(LogbookTimeline.assemble(started + [recent], topology: topology()).first?.causeID == nil)
        let new = decode([event("b", object: "web-bbb-1", minutesAgo: 10, message: "Back-off restarting failed container web in pod web-bbb-1")])
        #expect(LogbookTimeline.assemble(LogbookSources.startingRestarts(restarts, events: new) + [recent], topology: topology()).first?.causeID == "rollout")
        // Waiting for an image is not a restart back-off, and another container's is not this one's.
        for message in ["Back-off pulling image \"web\"", "Back-off restarting failed container sidecar in pod web-bbb-1"] {
            let other = decode([event("b", object: "web-bbb-1", minutesAgo: 10, message: message)])
            #expect(LogbookSources.startingRestarts(restarts, events: other)[0].startUnknown)
        }
    }

    @Test func aProblemOnAKnownNodeIsNotBlamedOnAnotherNodeOfTheWorkload() {
        var t = topology()
        var second = pod("web-bbb-2")
        second["spec"] = ["nodeName": "node-2"]
        t.add(pods: [second])
        let node2 = change("node", 10, kind: .node, object: LogbookObject(.node, namespace: nil, name: "node-2"), node: "node-2")
        #expect(LogbookTimeline.assemble([warning("w", 5, node: "node-1"), node2], topology: t).first?.causeID == nil)
        #expect(LogbookTimeline.assemble([warning("w", 5), node2], topology: t).first?.causeID == "node")
    }

    @Test func aNodeThatCameBackExplainsOneRestartButNoCrashLoop() {
        var node = change("node", 10, kind: .node, object: LogbookObject(.node, namespace: nil, name: "node-1"), node: "node-1")
        var loop = warning("w", 2, node: "node-1")
        loop.since = ago(9)
        let event = LogbookEntry(id: "e", time: ago(5), kind: .event, severity: .warning, object: loop.object, title: "Unhealthy", source: "test",
                                 workload: webKey, node: "node-1")
        #expect(LogbookTimeline.assemble([loop, node], topology: topology()).first?.causeID == nil)
        #expect(LogbookTimeline.assemble([event, node], topology: topology()).first?.causeID == nil)
        #expect(LogbookTimeline.assemble([warning("w", 5, node: "node-1"), node], topology: topology()).first?.causeID == "node")
        // A node that stopped being Ready can be behind all of them.
        node.severity = .warning
        for problem in [loop, event] { #expect(LogbookTimeline.assemble([problem, node], topology: topology()).first { $0.id == problem.id }?.causeID == "node") }
    }

    @Test func repeatedNewStyleEventsUseTheSeries() {
        var repeated = event("s", object: "web-bbb-1", minutesAgo: 30)
        repeated = ["metadata": repeated["metadata"]!, "involvedObject": repeated["involvedObject"]!, "reason": "BackOff", "type": "Warning",
                    "eventTime": .string(at(33)), "series": ["count": 12, "lastObservedTime": .string(at(2))]]
        let entry = LogbookSources.events(decode([repeated]), topology: topology())[0]
        #expect(entry.count == 12)
        #expect(entry.time == ago(2))
        #expect(entry.since == ago(33))
    }

    @Test func jobsAndTheirPodsBelongToTheCronJob() {
        var t = LogbookTopology()
        t.add(jobs: [["metadata": ["name": "backup-1", "namespace": "apps", "ownerReferences": owner("CronJob", "backup")], "spec": ["template": template("b:1")]]])
        t.add(pods: [["metadata": ["name": "backup-1-x", "namespace": "apps", "ownerReferences": owner("Job", "backup-1")], "spec": ["nodeName": "node-1"]]])
        let cron = LogbookWorkloadKey(kind: "CronJob", namespace: "apps", name: "backup")
        #expect(t.workload(of: LogbookObject(.job, namespace: "apps", name: "backup-1")) == cron)
        #expect(t.workload(of: LogbookObject(.pod, namespace: "apps", name: "backup-1-x")) == cron)
        #expect(t.workloads[cron]?.configs.contains("ConfigMap/web-config") == true)
        let events = LogbookSources.events(decode([event("e", object: "backup-1-x", minutesAgo: 1)]), topology: t)
        let all = LogbookTimeline.assemble(events, topology: t)
        for focus in [LogbookTimeline.Focus(kind: "CronJob", namespace: "apps", name: "backup"), .init(kind: "Job", namespace: "apps", name: "backup-1")] {
            #expect(LogbookTimeline.page(all, query: .init(since: ago(60), focus: focus)).total == 1)
        }
    }

    // MARK: Causes

    @Test func theClosestEarlierRelatedChangeIsNamedAsPossibleCause() {
        let config = LogbookObject(.configMap, namespace: "apps", name: "web-config")
        let assembled = LogbookTimeline.assemble([
            warning("crash", 5),
            change("old-rollout", 25, kind: .rollout, object: LogbookObject(.deployment, namespace: "apps", name: "web"), workload: webKey),
            change("config", 9, object: config),
            change("unrelated", 6, object: LogbookObject(.configMap, namespace: "apps", name: "other")),
            change("after", 1, object: config),
        ], topology: topology())
        let crash = assembled.first { $0.id == "crash" }
        #expect(crash?.causeID == "config")
        #expect(crash?.cause == "Possible cause: config, 4 min before.")
    }

    @Test func nodeAndHelmReleaseCountAndTheWindowIsThirtyMinutes() {
        let node = change("node", 10, kind: .node, object: LogbookObject(.node, namespace: nil, name: "node-1"), node: "node-1")
        #expect(LogbookTimeline.assemble([warning("w", 5, node: "node-1"), node], topology: topology()).first?.causeID == "node")
        let release = change("helm", 10, kind: .helm, object: LogbookObject(kind: "Release", namespace: "apps", name: "shop"))
        #expect(LogbookTimeline.assemble([warning("w", 5), release], topology: topology()).first?.causeID == "helm")
        let stale = change("stale", 40, kind: .rollout, object: LogbookObject(.deployment, namespace: "apps", name: "web"), workload: webKey)
        #expect(LogbookTimeline.assemble([warning("w", 5), stale], topology: topology()).first?.causeID == nil)
        let edge = change("edge", 35, kind: .rollout, object: LogbookObject(.deployment, namespace: "apps", name: "web"), workload: webKey)
        #expect(LogbookTimeline.assemble([warning("w", 5), edge], topology: topology()).first?.causeID == "edge")
        // A normal entry gets none, and a node never causes itself.
        #expect(LogbookTimeline.assemble([node], topology: topology()).first?.causeID == nil)
    }

    // MARK: Merging and filtering

    @Test func orderIsDeterministicAndDuplicatesMerge() {
        let object = LogbookObject(.configMap, namespace: "apps", name: "a")
        let entries = [change("b", 3, object: object), change("a", 3, object: object), change("c", 1, object: object), change("a", 3, object: object)]
        let one = LogbookTimeline.assemble(entries, topology: LogbookTopology())
        let two = LogbookTimeline.assemble(entries.reversed(), topology: LogbookTopology())
        #expect(one == two)
        #expect(one.map(\.id) == ["c", "a", "b"])
    }

    @Test func filtersRangeNamespaceTextAndCap() {
        var entries = (0..<2_100).map { change("c\($0)", Double($0) / 100, object: LogbookObject(.configMap, namespace: "apps", name: "a")) }
        entries.append(change("elsewhere", 1, object: LogbookObject(.configMap, namespace: "other", name: "a")))
        entries.append(change("node", 1, kind: .node, object: LogbookObject(.node, namespace: nil, name: "n"), node: "n"))
        entries.append(change("ancient", 100_000, object: LogbookObject(.configMap, namespace: "apps", name: "a")))
        let all = LogbookTimeline.assemble(entries, topology: LogbookTopology())
        let page = LogbookTimeline.page(all, query: .init(since: ago(60), namespace: "apps"))
        #expect(page.entries.count == LogbookTimeline.maxEntries)
        #expect(page.total == 2_101)
        #expect(!page.entries.contains { $0.id == "elsewhere" || $0.id == "ancient" })
        #expect(LogbookTimeline.page(all, query: .init(since: ago(60), kinds: [.node])).entries.map(\.id) == ["node"])
        #expect(LogbookTimeline.page(all, query: .init(since: ago(60), text: "elsewhere")).entries.map(\.id) == ["elsewhere"])
    }

    @Test func focusKeepsTheWorkloadWhatItOwnsAndNamedCauses() {
        let config = change("config", 9, object: LogbookObject(.configMap, namespace: "apps", name: "web-config"))
        let other = change("other", 4, object: LogbookObject(.configMap, namespace: "apps", name: "zzz"))
        let all = LogbookTimeline.assemble([warning("crash", 5), config, other], topology: topology())
        let page = LogbookTimeline.page(all, query: .init(since: ago(60), focus: .init(kind: "Deployment", namespace: "apps", name: "web")))
        #expect(page.entries.map(\.id) == ["crash", "config"])
    }
}

// MARK: - Loader and tool

private actor Calls {
    var namespaces: [String] = []
    func scope(_ kind: String, _ namespace: String?) { namespaces.append("\(kind):\(namespace ?? "*")") }
    var listed: [String] = []
    var tokens: [String?] = []
    var running = 0
    var peak = 0
    func begin(_ name: String, token: String?) {
        listed.append(name)
        tokens.append(token)
        running += 1
        peak = max(peak, running)
    }
    func end() { running -= 1 }
}

/// A cluster with something in every source; kinds in `forbidden` answer 403. Secrets exist only as metadata.
private func fixtureAccess(forbidden: Set<String> = [], calls: Calls = Calls(), gitops: GitOpsRights = .none,
                           helmContinues: Bool = false, pause: Duration = .zero) -> ReadOnlyKubeAccess {
    @Sendable func gate(_ kind: ResourceKind) throws {
        if forbidden.contains(kind.plural) { throw KubeError.forbidden(verb: "list", resource: kind.plural, namespace: nil, message: "no") }
    }
    return ReadOnlyKubeAccess(
        discovery: {
            if gitops == .discoveryForbidden { throw KubeError.forbidden(verb: "get", resource: "apis", namespace: nil, message: "no") }
            if gitops == .none { return DiscoveryInfo(resources: []) }
            return DiscoveryInfo(resources: [APIResource(name: "applications", singularName: "application", namespaced: true, kind: "Application",
                                                         verbs: ["list"], shortNames: nil, group: "argoproj.io", version: "v1alpha1")])
        },
        listMetadataCapped: { kind, _, _, _ in
            try gate(kind)
            let meta = ObjectMeta(name: "sh.helm.release.v1.shop.v1", namespace: "apps", labels: ["owner": "helm", "name": "shop", "version": "1", "status": "deployed"],
                                  annotations: ["kubectl.kubernetes.io/last-applied-configuration": secretValue], creationTimestamp: ago(30))
            return ObjectMetadataList(kind: kind, items: kind == .secret ? [meta] : [], resourceVersion: nil,
                                      continueToken: helmContinues ? "more" : nil)
        },
        listRaw: { kind, namespace, options in
            await calls.begin(kind.plural, token: options.continueToken)
            await calls.scope(kind.plural, namespace)
            try? await Task.sleep(for: pause)
            await calls.end()
            try gate(kind)
            if kind.plural == "applications" {
                if gitops == .forbidden || (gitops == .oneNamespace && namespace == nil) {
                    throw KubeError.forbidden(verb: "list", resource: kind.plural, namespace: namespace, message: "no")
                }
                let all = [application("shop", in: "argocd", deploysTo: "apps"), application("private", in: "argocd", deploysTo: "payroll"),
                           application("local", in: "apps", deploysTo: "apps")]
                return ["items": .array(all.filter { namespace == nil || $0.value(at: "metadata.namespace")?.stringValue == namespace })]
            }
            // Secrets are never listed with their payloads.
            #expect(kind != .secret)
            switch kind.plural {
            case "deployments": return ["items": [deployment]]
            case "replicasets": return ["items": [replicaSet("web-bbb", revision: 2, image: "nginx:1.26", minutesAgo: 20)]]
            case "pods":
                if options.continueToken == nil { return ["items": [pod("web-bbb-1", finished: 4)], "metadata": ["continue": "next"]] }
                return ["items": [pod("web-bbb-2", finished: 3)]]
            case "events": return ["items": [event("e", object: "web-bbb-1", minutesAgo: 2, message: "password=\(secretValue)")]]
            default: return ["items": []]
            }
        },
        listEdits: { kind, _, _, _ in
            try gate(kind)
            guard kind == .secret || kind == .configMap else { return EditRecordPage(items: []) }
            return EditRecordPage(items: [ObjectEditRecord(name: kind == .secret ? "web-token" : "web-config", namespace: "apps",
                                                           edits: [FieldEdit(manager: "kubectl", time: ago(25))])])
        })
}

private func reads(_ access: ReadOnlyKubeAccess) -> LogbookReads {
    LogbookReads(discovery: access.discovery, listRaw: access.listRaw, listEdits: access.listEdits, listMetadata: access.listMetadataCapped)
}

private enum GitOpsRights { case none, everywhere, oneNamespace, forbidden, discoveryForbidden }

private func application(_ name: String, in namespace: String, deploysTo destination: String) -> JSONValue {
    ["metadata": ["name": .string(name), "namespace": .string(namespace)], "spec": ["destination": ["namespace": .string(destination)]],
     "status": ["history": [["id": 1, "revision": .string(String(repeating: "b", count: 40)), "deployedAt": .string(at(12))]]]]
}

@Suite("Logbook loading")
struct LogbookLoaderTests {
    @Test func readsEverySourcePagesAndKeepsSecretsOut() async throws {
        let calls = Calls()
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess(calls: calls)), namespace: nil)
        let entries = snapshot.timeline()
        #expect(Set(entries.map(\.kind)) == [.rollout, .helm, .configEdit, .event, .restart])
        #expect(entries.filter { $0.kind == .restart }.count == 2)
        #expect(await calls.tokens.contains("next"))
        #expect(await calls.peak <= LogbookLoader.width)
        #expect(snapshot.problems.isEmpty)
        #expect(!String(describing: entries).contains(secretValue))
    }

    @Test(arguments: ["deployments", "replicasets", "controllerrevisions", "pods", "nodes", "events", "secrets", "configmaps", "services"])
    func aForbiddenSourceIsSaidAndTheOthersStillShow(_ plural: String) async throws {
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess(forbidden: [plural])), namespace: nil)
        #expect(snapshot.problems.contains { $0.message == "You are not allowed to list them." })
        #expect(!snapshot.timeline().isEmpty)
    }

    @Test func theCapStopsPagingAndSaysSo() async throws {
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess()), namespace: nil, maxItems: 1)
        #expect(snapshot.problems.contains { $0.source == "Pods" && $0.message == "Only the first 1 were read." })
    }

    @Test func gitOpsAppsOutsideTheNamespaceAreListedClusterWideAndKeptWhenRelated() async throws {
        let calls = Calls()
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess(calls: calls, gitops: .everywhere)), namespace: "apps")
        #expect(await calls.namespaces.contains("applications:*"))
        let page = LogbookTimeline.page(snapshot.timeline(), query: .init(since: ago(60), namespace: "apps", kinds: [.gitops]))
        // In another namespace but deploying here, and one that is here. Not the one that has nothing to do with it.
        #expect(Set(page.entries.compactMap(\.object?.name)) == ["shop", "local"])
        #expect(!String(describing: snapshot.entries).contains("payroll"))
    }

    @Test func gitOpsFallsBackToTheNamespaceAndSaysSo() async throws {
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess(gitops: .oneNamespace)), namespace: "apps")
        #expect(snapshot.entries.filter { $0.kind == .gitops }.compactMap(\.object?.name) == ["local"])
        #expect(snapshot.problems.map(\.message) == ["You may not list them in every namespace; only those in apps were read."])
    }

    @Test(arguments: [GitOpsRights.forbidden, .discoveryForbidden])
    private func forbiddenGitOpsIsSaid(_ rights: GitOpsRights) async throws {
        for namespace in [nil, "apps"] {
            let snapshot = try await LogbookLoader.load(reads(fixtureAccess(gitops: rights)), namespace: namespace)
            #expect(snapshot.problems.contains { $0.message == "You are not allowed to list them." && ["Applications", "GitOps"].contains($0.source) })
            #expect(!snapshot.entries.contains { $0.kind == .gitops })
            #expect(!snapshot.timeline().isEmpty)
        }
    }

    @Test func helmRecordsPastTheCapAreSaid() async throws {
        let snapshot = try await LogbookLoader.load(reads(fixtureAccess(helmContinues: true)), namespace: nil)
        #expect(snapshot.problems.map(\.source) == ["Helm releases"])
    }

    @Test func twoLoadsOfOneClusterShareTheLimit() async throws {
        let calls = Calls()
        let access = reads(fixtureAccess(calls: calls, pause: .milliseconds(20)))
        async let one = LogbookLoader.load(access, cluster: "shared", namespace: nil)
        async let two = LogbookLoader.load(access, cluster: "shared", namespace: nil)
        _ = try await (one, two)
        #expect(await calls.peak <= LogbookLoader.width)
        #expect(await calls.peak > 1)
    }

    @Test func pagesAreCutDownAsTheyArrive() {
        let kept = LogbookTrim.object(deployment)
        #expect(!String(describing: kept).contains(secretValue))
        #expect(LogbookTopology.configs(inPodSpec: kept.value(at: "spec.template.spec") ?? .null) == ["ConfigMap/web-config"])
        #expect(FieldEdit.list(in: kept) == FieldEdit.list(in: deployment))
    }

    @Test func cancellationStopsTheLoad() async {
        let access = ReadOnlyKubeAccess(listRaw: { _, _, _ in
            try await Task.sleep(for: .seconds(30))
            return [:]
        })
        let task = Task { try await LogbookLoader.load(reads(access), namespace: nil) }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func whatChangedToolAnswersThroughTheGateWithoutLocalChanges() async {
        let source = FakeToolboxSource([testCluster("dev"), testCluster("prod", env: .production)], access: { _ in fixtureAccess(forbidden: ["nodes"]) })
        let toolbox = ClusterToolbox(source: source, policy: ToolboxPolicy(caller: .beacon(client: "c"), settings: StaticToolboxSettings(beacon: ["c": BeaconScope(readClusters: ["dev"])])),
                                     extensions: [LogbookToolboxProvider(now: { now })])
        let out = await toolbox.call(.whatChanged, input: ["cluster": "dev"])
        #expect(!out.isError)
        #expect(out.json["total"]?.intValue ?? 0 > 3)
        #expect(out.json["not_readable"] != nil)
        #expect(out.json["note"]?.stringValue == LogbookTimeline.honestyNote)
        #expect(!out.text.contains(secretValue))
        #expect(out.text.contains("possible_cause"))
        let narrow = ClusterToolbox(source: FakeToolboxSource([testCluster("dev")], access: { _ in fixtureAccess(gitops: .oneNamespace) }),
                                    policy: ToolboxPolicy(caller: .beacon(client: "c"), settings: StaticToolboxSettings(beacon: ["c": BeaconScope(readClusters: ["dev"])])),
                                    extensions: [LogbookToolboxProvider(now: { now })])
        let scoped = await narrow.call(.whatChanged, input: ["cluster": "dev", "namespace": "apps"])
        #expect(scoped.text.contains("only those in apps were read"))
        #expect(!scoped.text.contains("payroll"))
        let limited = await toolbox.call(.whatChanged, input: ["cluster": "dev", "limit": 1, "since_minutes": 15, "object_name": "web"])
        #expect(limited.json["entries"]?.arrayValue?.count == 1)
        let bad = await toolbox.call(.whatChanged, input: ["cluster": "dev", "object_name": "../etc"])
        #expect(bad.isError)
        // A hidden cluster never reaches the provider.
        let hidden = await toolbox.call(.whatChanged, input: ["cluster": "prod"])
        #expect(hidden.json["error"]?.stringValue == "cluster_not_found")
        #expect(!source.touchedClusters.contains("prod"))
    }
}
