import Foundation

/// Merging, ordering, cause finding and filtering. Pure and deterministic: the same input gives the same list.
public enum LogbookTimeline {
    public static let maxEntries = 2_000
    public static let causeWindow: TimeInterval = 30 * 60
    public static let honestyNote = "Kubernetes keeps events for about an hour, so older periods show fewer entries."

    /// One workload (or, without a kind, every workload of this name) and what it owns.
    public struct Focus: Sendable, Hashable {
        public var kind: String?
        public var namespace: String?
        public var name: String
        public init(kind: String? = nil, namespace: String? = nil, name: String) {
            self.kind = kind
            self.namespace = namespace
            self.name = name
        }

        func matches(_ entry: LogbookEntry) -> Bool {
            func same(_ k: String, _ ns: String?, _ n: String) -> Bool {
                n == name && (kind == nil || k == kind) && (namespace == nil || ns == namespace)
            }
            if let w = entry.workload, same(w.kind, w.namespace, w.name) { return true }
            if entry.about.contains(where: { same($0.kind, $0.namespace, $0.name) }) { return true }
            if let o = entry.object, same(o.kind, o.namespace, o.name) { return true }
            return false
        }
    }

    public struct Query: Sendable, Hashable {
        public var since: Date
        public var namespace: String?
        /// A selection of several namespaces; empty means no such narrowing.
        public var namespaces: Set<String>
        public var kinds: Set<LogbookKind>
        public var text: String
        public var focus: Focus?
        public init(since: Date, namespace: String? = nil, kinds: Set<LogbookKind> = Set(LogbookKind.allCases), text: String = "", focus: Focus? = nil,
                    namespaces: Set<String> = []) {
            self.since = since
            self.namespace = namespace
            self.namespaces = namespaces
            self.kinds = kinds
            self.text = text
            self.focus = focus
        }
    }

    public struct Page: Sendable, Hashable {
        public var entries: [LogbookEntry]
        /// Entries that matched, before the cap.
        public var total: Int
        public init(entries: [LogbookEntry] = [], total: Int = 0) {
            self.entries = entries
            self.total = total
        }
    }

    static func newestFirst(_ a: LogbookEntry, _ b: LogbookEntry) -> Bool {
        if a.time != b.time { return a.time > b.time }
        if a.kind != b.kind { return a.kind.order < b.kind.order }
        return a.id < b.id
    }

    /// Every entry once (the newest of an id), newest first, with possible causes marked.
    public static func assemble(_ entries: [LogbookEntry], topology: LogbookTopology) -> [LogbookEntry] {
        var byID: [String: LogbookEntry] = [:]
        for entry in entries {
            if let old = byID[entry.id], newestFirst(old, entry) { continue }
            byID[entry.id] = entry
        }
        return markCauses(byID.values.map { annotate($0, topology: topology) }.sorted(by: newestFirst), topology: topology)
    }

    /// Adds what an entry concerns beyond its own object.
    static func annotate(_ entry: LogbookEntry, topology: LogbookTopology) -> LogbookEntry {
        var out = entry
        if let object = entry.object {
            if object.kind == "Pod", let job = topology.job(ofPod: object.name, namespace: object.namespace ?? "") { out.about.insert(job) }
            if entry.kind == .gitops {
                out.about.formUnion(topology.workloads(managedBy: LogbookTopology.gitopsID(kind: object.kind, namespace: object.namespace, name: object.name)))
                out.otherNamespaces.formUnion(out.about.map(\.namespace))
            }
        }
        return out
    }

    /// For each warning, the closest earlier related change within 30 minutes.
    static func markCauses(_ sorted: [LogbookEntry], topology: LogbookTopology) -> [LogbookEntry] {
        let changes = sorted.filter(\.isChange)          // newest first
        return sorted.map { entry in
            guard entry.severity == .warning, !entry.startUnknown else { return entry }
            let at = entry.since ?? entry.time
            // `changes` is newest first: skip what came after the problem, then take the first related one inside the window.
            var low = 0, high = changes.count
            while low < high {
                let middle = (low + high) / 2
                if changes[middle].time > at { low = middle + 1 } else { high = middle }
            }
            var out = entry
            var index = low
            while index < changes.count, at.timeIntervalSince(changes[index].time) <= causeWindow {
                let change = changes[index]
                if change.id != entry.id, isRelated(change, to: entry, topology: topology) {
                    let minutes = Int(at.timeIntervalSince(change.time) / 60)
                    out.cause = "Possible cause: \(change.title), \(minutes < 1 ? "just" : "\(minutes) min") before."
                    out.causeID = change.id
                    break
                }
                index += 1
            }
            return out
        }
    }

    /// Same workload, its config, the release or GitOps object that manages it, or its node.
    static func isRelated(_ change: LogbookEntry, to problem: LogbookEntry, topology: LogbookTopology) -> Bool {
        // The same node: an unready node and what happened to it, or a pod and its node.
        if change.kind == .node {
            guard let node = change.node else { return false }
            if problem.kind == .node { return false }
            // A node that came back explains one restart (a reboot), not a crash loop or a failing probe.
            if change.severity == .normal, problem.kind != .restart || problem.since != nil { return false }
            // A problem that knows its node is only that node's; the workload's other nodes are for problems without one.
            if let own = problem.node { return own == node }
            return problem.workload.flatMap { topology.workloads[$0]?.nodes.contains(node) } ?? false
        }
        if let a = change.object, let b = problem.object, a.kind == b.kind, a.name == b.name, a.namespace == b.namespace { return true }
        guard let key = problem.workload else { return false }
        if change.workload == key { return true }
        guard let workload = topology.workloads[key], let object = change.object else { return false }
        switch change.kind {
        case .configEdit, .wheelhouse:
            return object.namespace == key.namespace && workload.configs.contains("\(object.kind)/\(object.name)")
        case .helm:
            return object.namespace == key.namespace && workload.releases.contains(object.name)
        case .gitops:
            return workload.gitops.contains(LogbookTopology.gitopsID(kind: object.kind, namespace: object.namespace, name: object.name))
        default: return false
        }
    }

    /// The entries of one view or tool call, capped. `assembled` must come from ``assemble(_:topology:)``.
    public static func page(_ assembled: [LogbookEntry], query: Query, limit: Int = maxEntries) -> Page {
        let needle = query.text.trimmingCharacters(in: .whitespaces)
        var kept = assembled.filter { entry in
            guard entry.time >= query.since, query.kinds.contains(entry.kind) else { return false }
            // Cluster-scoped entries (nodes) stay under a namespace filter: they affect what runs in it.
            if let object = entry.object, object.resourceKind?.namespaced != false, object.kind != "Node" {
                func outside(_ wanted: Set<String>) -> Bool {
                    !(object.namespace.map(wanted.contains) ?? false) && entry.otherNamespaces.isDisjoint(with: wanted)
                }
                if let namespace = query.namespace, outside([namespace]) { return false }
                if !query.namespaces.isEmpty, outside(query.namespaces) { return false }
            }
            if let focus = query.focus, !focus.matches(entry) { return false }
            if needle.isEmpty { return true }
            return [entry.title, entry.detail, entry.object?.namespace ?? "", entry.cause ?? ""].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        // Under a focus, a change that another entry names as its possible cause (a config, a node) is shown too.
        if query.focus != nil {
            let causes = Set(kept.compactMap(\.causeID)).subtracting(kept.map(\.id))
            if !causes.isEmpty {
                kept += assembled.filter { causes.contains($0.id) && query.kinds.contains($0.kind) && $0.time >= query.since }
                kept.sort(by: newestFirst)
            }
        }
        return Page(entries: Array(kept.prefix(limit)), total: kept.count)
    }
}
