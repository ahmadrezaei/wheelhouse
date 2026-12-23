import Foundation

/// Turns what the API returns into Logbook entries. One pure function per source.
public enum LogbookSources {
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private static func meta(_ object: JSONValue) -> (name: String, namespace: String?, created: Date?)? {
        guard let name = object.value(at: "metadata.name")?.stringValue else { return nil }
        return (name, object.value(at: "metadata.namespace")?.stringValue, date(object.value(at: "metadata.creationTimestamp")?.stringValue))
    }

    // MARK: Rollouts

    struct Revision {
        var owner: LogbookWorkloadKey
        var revision: Int
        var objectName: String
        var created: Date?
        var images: [(container: String, image: String)]
    }

    private static func images(_ template: JSONValue) -> [(container: String, image: String)] {
        ((template.value(at: "spec.initContainers")?.arrayValue ?? []) + (template.value(at: "spec.containers")?.arrayValue ?? [])).compactMap { c in
            guard let name = c["name"]?.stringValue, let image = c["image"]?.stringValue else { return nil }
            return (name, image)
        }
    }

    private static func revision(_ object: JSONValue, owners: Set<String>, number: Int?, template: JSONValue) -> Revision? {
        guard let meta = meta(object), let number,
              let owner = (object.value(at: "metadata.ownerReferences")?.arrayValue ?? []).first(where: { owners.contains($0["kind"]?.stringValue ?? "") }),
              let kind = owner["kind"]?.stringValue, let name = owner["name"]?.stringValue else { return nil }
        return Revision(owner: LogbookWorkloadKey(kind: kind, namespace: meta.namespace ?? "", name: name), revision: number,
                        objectName: meta.name, created: meta.created, images: images(template))
    }

    /// Deployments from their ReplicaSets, StatefulSets and DaemonSets from their ControllerRevisions.
    public static func rollouts(replicaSets: [JSONValue], controllerRevisions: [JSONValue]) -> [LogbookEntry] {
        var revisions = replicaSets.compactMap { rs -> Revision? in
            let number = rs.value(at: "metadata.annotations")?[RolloutHistory.revisionAnnotation]?.stringValue.flatMap(Int.init)
            return revision(rs, owners: ["Deployment"], number: number, template: rs.value(at: "spec.template") ?? .null)
        }
        revisions += controllerRevisions.compactMap { cr in
            revision(cr, owners: ["StatefulSet", "DaemonSet"], number: cr["revision"]?.intValue, template: cr.value(at: "data.spec.template") ?? .null)
        }
        return Dictionary(grouping: revisions, by: \.owner).values.flatMap { group -> [LogbookEntry] in
            let ordered = group.sorted { ($0.revision, $0.objectName) < ($1.revision, $1.objectName) }
            return ordered.enumerated().compactMap { index, r in
                guard let time = r.created else { return nil }
                let previous = index > 0 ? ordered[index - 1] : nil
                var detail = changes(from: previous?.images, to: r.images)
                if let before = previous?.created, before > time {
                    detail += " Reuses an earlier template (a rollback); the time is when it was first created."
                }
                let kind: ResourceKind = r.owner.kind == "Deployment" ? .deployment : r.owner.kind == "StatefulSet" ? .statefulSet : .daemonSet
                return LogbookEntry(id: "rollout/\(r.owner.namespace)/\(r.objectName)", time: time, kind: .rollout,
                                    object: LogbookObject(kind, namespace: r.owner.namespace, name: r.owner.name),
                                    title: "\(r.owner.name) rolled out revision \(r.revision)", detail: LogbookText.clean(detail),
                                    source: "\(r.owner.kind) history", isChange: true, workload: r.owner)
            }
        }
    }

    static func changes(from old: [(container: String, image: String)]?, to new: [(container: String, image: String)]) -> String {
        guard let old else {
            return new.isEmpty ? "" : "Images: " + new.map { "\($0.container) \($0.image)" }.joined(separator: ", ") + "."
        }
        let before = Dictionary(old.map { ($0.container, $0.image) }, uniquingKeysWith: { a, _ in a })
        let after = Set(new.map(\.container))
        var parts = new.compactMap { c, image -> String? in
            guard let was = before[c] else { return "\(c) added with \(image)" }
            return was == image ? nil : "\(c): \(was) → \(image)"
        }
        parts += old.filter { !after.contains($0.container) }.map { "\($0.container) removed" }
        return parts.isEmpty ? "Images unchanged." : "Images: " + parts.joined(separator: ", ") + "."
    }

    /// A Deployment whose rollout stopped progressing.
    public static func stalledRollouts(deployments: [JSONValue]) -> [LogbookEntry] {
        deployments.compactMap { d in
            guard let meta = meta(d),
                  let condition = (d.value(at: "status.conditions")?.arrayValue ?? []).first(where: { $0["type"]?.stringValue == "Progressing" }),
                  condition["status"]?.stringValue == "False",
                  let time = date(condition["lastUpdateTime"]?.stringValue ?? condition["lastTransitionTime"]?.stringValue) else { return nil }
            let namespace = meta.namespace ?? ""
            return LogbookEntry(id: "rollout-failed/\(namespace)/\(meta.name)", time: time, kind: .rollout, severity: .warning,
                                object: LogbookObject(.deployment, namespace: namespace, name: meta.name),
                                title: "\(meta.name) rollout is not progressing",
                                detail: LogbookText.clean(condition["message"]?.stringValue ?? condition["reason"]?.stringValue ?? ""),
                                source: "Deployment status", workload: LogbookWorkloadKey(kind: "Deployment", namespace: namespace, name: meta.name))
        }
    }

    // MARK: Helm

    /// `created` is the record's creation time by "namespace/object name": Helm rewrites the `modifiedAt` label of an old
    /// revision when it marks it superseded, so the label is not when that revision happened.
    public static func helm(_ releases: [HelmReleaseSummary], created: [String: Date]) -> [LogbookEntry] {
        releases.flatMap(\.history).compactMap { r in
            guard let time = created["\(r.namespace)/\(r.objectName)"] ?? r.modifiedAt else { return nil }
            let title = r.revision == 1 ? "Helm installed \(r.name)" : "Helm release \(r.name): revision \(r.revision)"
            return LogbookEntry(id: "helm/\(r.namespace)/\(r.name)/\(r.revision)", time: time, kind: .helm,
                                severity: r.status == .failed ? .warning : .normal,
                                object: LogbookObject(kind: "Release", namespace: r.namespace, name: r.name),
                                title: title, detail: "Revision \(r.revision), status \(r.status.rawValue).", source: "Helm", isChange: true)
        }
    }

    // MARK: GitOps

    public static func gitops(_ apps: [GitOpsApp]) -> [LogbookEntry] {
        apps.flatMap { app -> [LogbookEntry] in
            let object = LogbookObject(app.kind, namespace: app.namespace, name: app.name)
            let targets = namespaces(of: app)
            func entry(_ suffix: String, _ time: Date, _ title: String, _ detail: String, warning: Bool = false) -> LogbookEntry {
                var out = LogbookEntry(id: "gitops/\(app.id)/\(suffix)", time: time, kind: .gitops, severity: warning ? .warning : .normal, object: object,
                                       title: title, detail: LogbookText.clean(detail), source: app.tool == .flux ? "Flux" : "Argo CD", isChange: true)
                out.otherNamespaces = targets
                return out
            }
            if app.flavor == .argoApplication {
                let argo = ArgoView(raw: app.raw)
                var out = argo.history.compactMap { h -> LogbookEntry? in
                    guard let time = h.deployedAt else { return nil }
                    let revision = GitOpsRevision.short(h.revision ?? h.revisions.first) ?? "an unknown revision"
                    return entry("history-\(h.id)", time, "\(app.name) synced to \(revision)", h.initiatedBy.map { "Started by \($0)." } ?? "")
                }
                if let op = argo.operationState, ["Failed", "Error"].contains(op.phase), let time = op.finishedAt ?? op.startedAt {
                    out.append(entry("failed", time, "\(app.name) sync failed", op.message ?? "", warning: true))
                }
                return out
            }
            let flux = FluxView(raw: app.raw, flavor: app.flavor)
            var out: [LogbookEntry] = []
            if app.flavor == .fluxHelmRelease {
                out += flux.helmHistory.compactMap { h -> LogbookEntry? in
                    guard let time = h.deployed else { return nil }
                    let chart = [h.chartName, h.chartVersion].compactMap { $0 }.joined(separator: " ")
                    return entry("history-\(h.version ?? 0)", time, "\(app.name) deployed \(chart)", h.status.map { "Status \($0)." } ?? "",
                                 warning: h.status == "failed")
                }
            }
            if let ready = flux.readyCondition, let time = ready.lastTransition {
                if ready.status == "False" {
                    out.append(entry("failed", time, "\(app.kind.kind) \(app.name) failed: \(ready.reason ?? "not ready")", ready.message ?? "", warning: true))
                } else if ready.isTrue, out.isEmpty, let revision = GitOpsRevision.short(flux.lastAppliedRevision) {
                    out.append(entry("applied-\(revision)", time, "\(app.kind.kind) \(app.name) applied \(revision)", ""))
                }
            }
            return out
        }
    }

    /// The namespaces an app deploys into, from its destination, target namespace and the objects it reports.
    static func namespaces(of app: GitOpsApp) -> Set<String> {
        var out: [String?] = []
        if app.flavor == .argoApplication {
            let argo = ArgoView(raw: app.raw)
            out = [argo.destinationNamespace] + argo.resources.map(\.namespace)
        } else {
            out = [app.raw.value(at: "spec.targetNamespace")?.stringValue] + FluxView(raw: app.raw, flavor: app.flavor).inventory.map(\.namespace)
        }
        return Set(out.compactMap { $0 }.filter { !$0.isEmpty })
    }

    // MARK: Config edits

    /// Writers whose changes are the cluster keeping itself up to date, not somebody changing it.
    static let controllerManagers: Set<String> = [
        "kube-controller-manager", "kube-scheduler", "kubelet", "kube-apiserver", "cloud-controller-manager", "kube-proxy",
        "endpoint-controller", "endpointslice-controller", "deployment-controller", "replicaset-controller", "service-controller",
        "horizontal-pod-autoscaler", "vpa-recommender", "vpa-updater", "cluster-autoscaler", "metrics-server", "kube-aggregator",
        "aws-load-balancer-controller",
    ]

    /// The newest write of each object by someone who is not a controller. Only the manager and the time are used.
    public static func configEdits(_ records: [ObjectEditRecord], kind: ResourceKind) -> [LogbookEntry] {
        records.compactMap { record in
            // Helm's release records and the CA bundle the cluster publishes everywhere are not edits of configuration.
            if record.name.hasPrefix("sh.helm.release.") || record.name == "kube-root-ca.crt" { return nil }
            let writes = record.edits.filter { !$0.statusOnly && !controllerManagers.contains($0.manager) && $0.time != nil }
            guard let last = writes.max(by: { ($0.time ?? .distantPast, $0.manager) < ($1.time ?? .distantPast, $1.manager) }), let time = last.time else { return nil }
            let manager = last.manager.isEmpty ? "an unnamed writer" : LogbookText.clean(last.manager, limit: 100)
            let workload: LogbookWorkloadKey? = [.deployment, .statefulSet, .daemonSet].contains(kind)
                ? LogbookWorkloadKey(kind: kind.kind, namespace: record.namespace ?? "", name: record.name) : nil
            return LogbookEntry(id: "config/\(kind.kind)/\(record.namespace ?? "")/\(record.name)", time: time, kind: .configEdit,
                                object: LogbookObject(kind, namespace: record.namespace, name: record.name),
                                title: "\(kind.kind) \(record.name) last edited by \(manager)",
                                detail: "Kubernetes keeps only the latest edit, not what changed.", source: "Field managers",
                                isChange: true, workload: workload)
        }
    }

    public static func editRecords(in objects: [JSONValue]) -> [ObjectEditRecord] {
        objects.compactMap { object in
            guard let meta = meta(object) else { return nil }
            return ObjectEditRecord(name: meta.name, namespace: meta.namespace, edits: FieldEdit.list(in: object))
        }
    }

    // MARK: Events

    static func lastSeen(_ event: KubeEvent) -> Date? { event.series?.lastObservedTime ?? event.lastSeen }
    static func firstSeen(_ event: KubeEvent) -> Date? { event.firstTimestamp ?? event.eventTime ?? event.lastSeen }

    /// A container that restarted more than once has been failing since before its latest crash. The matching back-off event
    /// says since when; without one the start stays unknown.
    public static func startingRestarts(_ entries: [LogbookEntry], events: [KubeEvent]) -> [LogbookEntry] {
        var backOffs: [String: [KubeEvent]] = [:]
        for event in events where event.reason == "BackOff" && event.involvedObject.kind == "Pod" {
            let namespace = event.involvedObject.namespace ?? event.metadata.namespace ?? ""
            backOffs["\(namespace)/\(event.involvedObject.name ?? "")", default: []].append(event)
        }
        return entries.map { entry in
            guard entry.kind == .restart, entry.startUnknown, let object = entry.object, let container = entry.container else { return entry }
            let starts = (backOffs["\(object.namespace ?? "")/\(object.name)"] ?? []).filter { isRestartBackOff($0, container: container) }.compactMap(firstSeen)
            guard let start = starts.min() else { return entry }
            var out = entry
            out.since = min(start, entry.time)
            out.startUnknown = false
            return out
        }
    }

    /// "BackOff" is also how image pulls wait; only the restart kind, and only this container's, counts.
    private static func isRestartBackOff(_ event: KubeEvent, container: String) -> Bool {
        let message = event.message ?? ""
        guard message.contains("restarting failed container") else { return false }
        if let path = event.involvedObject.fieldPath, !path.isEmpty { return path.hasSuffix("{\(container)}") }
        return message.contains("restarting failed container \(container) ") || message.contains("restarting failed container=\(container) ")
    }

    /// Repeats of one reason about one object are folded into one entry with a count.
    public static func events(_ events: [KubeEvent], topology: LogbookTopology) -> [LogbookEntry] {
        let groups = Dictionary(grouping: events) { e in
            [e.involvedObject.namespace ?? e.metadata.namespace ?? "", e.involvedObject.kind ?? "", e.involvedObject.name ?? "", e.reason ?? "", e.type ?? ""]
                .joined(separator: "|")
        }
        return groups.compactMap { key, group in
            let ordered = group.sorted { (lastSeen($0) ?? .distantPast, $0.metadata.name) > (lastSeen($1) ?? .distantPast, $1.metadata.name) }
            guard let latest = ordered.first, let time = lastSeen(latest) else { return nil }
            let kind = latest.involvedObject.kind ?? "Object"
            let name = latest.involvedObject.name ?? ""
            let namespace = latest.involvedObject.namespace ?? (kind == "Node" ? nil : latest.metadata.namespace)
            var object = LogbookObject(kind: kind, namespace: namespace, name: name)
            object.resourceKind = latest.involvedObject.apiVersion.flatMap { KindResolver.resolve(apiVersion: $0, kind: kind) } ?? KindResolver.resolve(kind)
            // New-style repeating events count and date themselves in `series`.
            let count = group.reduce(0) { $0 + max($1.series?.count ?? $1.count ?? 1, 1) }
            let reason = latest.reason ?? "Event"
            return LogbookEntry(
                id: "event/\(key)", time: time, kind: .event, severity: latest.isWarning ? .warning : .normal, object: object,
                title: LogbookText.clean("\(reason): \(kind) \(name)", limit: 300), detail: LogbookText.clean(latest.message ?? ""),
                source: "Events", count: count,
                since: ordered.compactMap(firstSeen).min(), workload: topology.workload(of: object),
                node: kind == "Node" ? name : kind == "Pod" ? topology.node(ofPod: name, namespace: namespace ?? "") : nil)
        }
    }

    // MARK: Nodes

    public static func nodes(_ nodes: [JSONValue]) -> [LogbookEntry] {
        nodes.compactMap { node in
            guard let meta = meta(node),
                  let ready = (node.value(at: "status.conditions")?.arrayValue ?? []).first(where: { $0["type"]?.stringValue == "Ready" }),
                  let time = date(ready["lastTransitionTime"]?.stringValue) else { return nil }
            let isReady = ready["status"]?.stringValue == "True"
            return LogbookEntry(id: "node/\(meta.name)/\(isReady ? "ready" : "not-ready")/\(Int(time.timeIntervalSince1970))", time: time, kind: .node,
                                severity: isReady ? .normal : .warning, object: LogbookObject(.node, namespace: nil, name: meta.name),
                                title: isReady ? "Node \(meta.name) became Ready" : "Node \(meta.name) is not Ready",
                                detail: isReady ? "" : LogbookText.clean(ready["message"]?.stringValue ?? ready["reason"]?.stringValue ?? ""),
                                source: "Node conditions", isChange: true, node: meta.name)
        }
    }

    // MARK: Restarts

    public static func restarts(pods: [JSONValue], topology: LogbookTopology) -> [LogbookEntry] {
        pods.flatMap { pod -> [LogbookEntry] in
            guard let meta = meta(pod) else { return [] }
            let namespace = meta.namespace ?? ""
            let object = LogbookObject(.pod, namespace: namespace, name: meta.name)
            let statuses = (pod.value(at: "status.initContainerStatuses")?.arrayValue ?? []) + (pod.value(at: "status.containerStatuses")?.arrayValue ?? [])
            return statuses.compactMap { status in
                let count = status["restartCount"]?.intValue ?? 0
                guard count > 0, let container = status["name"]?.stringValue, let last = status.value(at: "lastState.terminated"),
                      let time = date(last["finishedAt"]?.stringValue) else { return nil }
                let exit = last["exitCode"]?.intValue
                let reason = last["reason"]?.stringValue ?? "exit \(exit ?? -1)"
                var detail = "Container \(container)" + (exit.map { ", exit code \($0)" } ?? "") + ", \(count) restart\(count == 1 ? "" : "s")."
                if status.value(at: "state.waiting.reason")?.stringValue == "CrashLoopBackOff" { detail += " In a crash loop now." }
                var entry = LogbookEntry(id: "restart/\(namespace)/\(meta.name)/\(container)", time: time, kind: .restart,
                                    severity: exit == 0 ? .normal : .warning, object: object,
                                    title: LogbookText.clean("\(meta.name) restarted (\(reason))", limit: 300), detail: LogbookText.clean(detail),
                                    source: "Pod status", workload: topology.workload(of: object), node: pod.value(at: "spec.nodeName")?.stringValue)
                entry.container = container
                entry.startUnknown = count > 1
                return entry
            }
        }
    }

    // MARK: Changes made from Wheelhouse

    /// The verbs Gangway records for a write it forwarded.
    private static let forwardedWrites: Set<String> = ["create", "replace", "patch", "delete", "evict"]

    /// The first word of a confirmation button that changes the cluster. A list of what counts, so that a new verb that only
    /// opens something ("Open Shell", "Start Forwarding", "Allow Connection") is never taken for a change.
    private static let changingWords: Set<String> = [
        "Abort", "Add", "Annotate", "Apply", "Cordon", "Create", "Delete", "Disable", "Drain", "Edit", "Enable", "Evict", "Expand", "Force",
        "Install", "Label", "Patch", "Pause", "Promote", "Reconcile", "Remove", "Rename", "Replace", "Reset", "Resize", "Restart",
        "Resume", "Retry", "Roll", "Rollback", "Rotate", "Scale", "Set", "Suspend", "Sync", "Taint", "Terminate", "Trigger",
        "Uncordon", "Uninstall", "Untaint", "Update", "Upgrade",
        "Uploaded",   // Cargo's own entry after a verified upload; its confirmation ("Upload…") is logged before the transfer runs
    ]

    private static func isChange(_ e: ActivityEntry) -> Bool {
        let first = e.verb.split(separator: " ").first.map(String.init) ?? ""
        guard forwardedWrites.contains(e.verb) || changingWords.contains(first) else { return false }
        let result = e.result.lowercased()
        return (result.hasPrefix("ok") || result.hasPrefix("forwarded")) && !result.contains("dry-run")
    }

    private static func originName(_ origin: ChangeOrigin) -> String {
        switch origin {
        case .ui: "Wheelhouse"
        case .chartRoom: "Chart Room"
        case .tides: "Tides"
        case .survey: "Survey"
        case .firstMate: "First Mate"
        case .beacon: "Beacon"
        case .terminal: "a Deck Terminal"
        case .rigging: "Rigging"
        }
    }

    /// The app's own audit entries for one cluster. Command lines are left out. A namespace is only ever the entry's own: one
    /// that did not record it is shown, but is not attributed to a workload and is nobody's possible cause.
    public static func activity(_ entries: [ActivityEntry], cluster: ClusterID, topology: LogbookTopology) -> [LogbookEntry] {
        entries.filter { $0.cluster == cluster && isChange($0) }.map { e in
            // "deployment/web" (the app) or "namespace/deployments/web" (Gangway).
            let parts = (e.object ?? "").split(separator: "/").map(String.init)
            var object: LogbookObject?
            var placed = true
            if parts.count >= 2 {
                let name = parts[parts.count - 1]
                let namespace = parts.count >= 3 ? parts[parts.count - 3] : e.namespace
                if let kind = KindResolver.resolve(parts[parts.count - 2]) {
                    object = LogbookObject(kind, namespace: namespace, name: name)
                    placed = !kind.namespaced || namespace != nil
                } else {
                    // A Helm release or a custom kind: whether it is namespaced is not known here, so without a namespace it is not placed.
                    let kind = parts[parts.count - 2]
                    object = LogbookObject(kind: kind == "release" ? "Release" : kind, namespace: namespace, name: name)
                    placed = namespace != nil
                }
            }
            let where_ = object?.namespace.map { " in \($0)" } ?? ""
            return LogbookEntry(id: "activity/\(e.time.timeIntervalSince1970)/\(e.verb)/\(object?.namespace ?? "")/\(e.object ?? "")", time: e.time,
                                kind: .wheelhouse, object: object,
                                title: LogbookText.clean([e.verb, e.object].compactMap { $0 }.joined(separator: " "), limit: 300),
                                detail: "Made from \(originName(e.origin))\(where_).", source: "This Mac's activity log", isChange: placed,
                                workload: placed ? object.flatMap(topology.workload(of:)) : nil)
        }
    }
}
