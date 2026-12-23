import Foundation
import Synchronization

/// The reads the Logbook needs, as closures, so both the app's client and the toolbox's read-only access can supply them.
public struct LogbookReads: Sendable {
    public typealias Discovery = @Sendable () async throws -> DiscoveryInfo
    public typealias ListRaw = @Sendable (ResourceKind, String?, ListOptions) async throws -> JSONValue
    public typealias ListEdits = @Sendable (ResourceKind, String?, String?, Int) async throws -> EditRecordPage

    /// Kind, namespace, label selector, the most items to return.
    public typealias ListMetadata = @Sendable (ResourceKind, String?, String?, Int) async throws -> ObjectMetadataList

    public var discovery: Discovery
    public var listRaw: ListRaw
    public var listEdits: ListEdits
    public var listMetadata: ListMetadata

    public init(discovery: @escaping Discovery, listRaw: @escaping ListRaw, listEdits: @escaping ListEdits,
                listMetadata: @escaping ListMetadata) {
        self.discovery = discovery
        self.listRaw = listRaw
        self.listEdits = listEdits
        self.listMetadata = listMetadata
    }

    public init(client: any KubeClientProtocol) {
        self.init(
            discovery: { try await client.discovery() },
            listRaw: { kind, namespace, options in try await client.listRaw(kind, namespace: namespace, options: options) },
            listEdits: { kind, namespace, token, limit in try await client.listEditRecords(kind: kind, namespace: namespace, continueToken: token, limit: limit) },
            listMetadata: { kind, namespace, selector, limit in
                try await client.listMetadata(kind: kind, namespace: namespace, labelSelector: selector, limit: limit)
            })
    }
}

/// What one load read. Events stay separate so a view can replace them with its live store's.
public struct LogbookSnapshot: Sendable {
    public var entries: [LogbookEntry]
    public var events: [KubeEvent]
    public var topology: LogbookTopology
    public var problems: [LogbookProblem]

    public init(entries: [LogbookEntry] = [], events: [KubeEvent] = [], topology: LogbookTopology = LogbookTopology(), problems: [LogbookProblem] = []) {
        self.entries = entries
        self.events = events
        self.topology = topology
        self.problems = problems
    }

    /// Everything merged and ordered, with possible causes.
    public func timeline(events live: [KubeEvent]? = nil, activity: [ActivityEntry] = [], cluster: ClusterID = "") -> [LogbookEntry] {
        LogbookTimeline.assemble(
            LogbookSources.startingRestarts(entries, events: live ?? events) + LogbookSources.events(live ?? events, topology: topology) + LogbookSources.activity(activity, cluster: cluster, topology: topology),
            topology: topology)
    }
}

/// Reads every source once: at most four requests at a time per cluster, pages of 500 with a hard cap, and one source that fails never
/// hides the others.
public enum LogbookLoader {
    public static let pageSize = 500
    public static let maxItems = 5_000
    public static let width = 4

    static let controllerRevision = ResourceKind.custom(group: "apps", version: "v1", kind: "ControllerRevision", plural: "controllerrevisions", namespaced: true)

    private enum Source: Hashable, Sendable {
        case list(ResourceKind)
        case edits(ResourceKind)
        case helm, gitops
    }

    private enum Payload: Sendable {
        case items([JSONValue])
        case events([KubeEvent])
        case records([ObjectEditRecord])
        case helm([LogbookEntry])
        case apps([GitOpsApp])
        case nothing
    }

    private struct Result: Sendable {
        var source: Source
        var payload: Payload
        var problems: [LogbookProblem] = []
    }

    /// `cluster` is what the limit of requests is counted against.
    public static func load(_ reads: LogbookReads, cluster: ClusterID = "", namespace: String?, includeEvents: Bool = true,
                            maxItems: Int = maxItems) async throws -> LogbookSnapshot {
        var sources: [Source] = [.list(.deployment), .list(.statefulSet), .list(.daemonSet), .list(.replicaSet), .list(controllerRevision), .list(.job),
                                 .list(.pod), .list(.node), .helm, .gitops]
        sources += [ResourceKind.configMap, .secret, .service, .ingress, .horizontalPodAutoscaler].map(Source.edits)
        if includeEvents { sources.append(.list(.event)) }

        var results: [Source: Result] = [:]
        try await withThrowingTaskGroup(of: Result.self) { group in
            var next = 0
            func start() {
                guard next < sources.count else { return }
                let source = sources[next]
                next += 1
                group.addTask {
                    try await LogbookSlots.shared.acquire(cluster)
                    do {
                        let result = try await read(source, reads: reads, namespace: namespace, maxItems: maxItems)
                        await LogbookSlots.shared.release(cluster)
                        return result
                    } catch {
                        await LogbookSlots.shared.release(cluster)
                        throw error
                    }
                }
            }
            for _ in 0..<width { start() }
            while let result = try await group.next() {
                results[result.source] = result
                start()
            }
        }
        try Task.checkCancellation()

        func items(_ kind: ResourceKind) -> [JSONValue] {
            if case .items(let items)? = results[.list(kind)]?.payload { return items }
            return []
        }
        var snapshot = LogbookSnapshot()
        var topology = LogbookTopology()
        topology.add(replicaSets: items(.replicaSet))
        topology.add(jobs: items(.job))
        for kind in [ResourceKind.deployment, .statefulSet, .daemonSet] { topology.add(workloads: items(kind), kind: kind.kind) }
        topology.add(pods: items(.pod))
        snapshot.topology = topology

        var entries = LogbookSources.rollouts(replicaSets: items(.replicaSet), controllerRevisions: items(controllerRevision))
        entries += LogbookSources.stalledRollouts(deployments: items(.deployment))
        entries += LogbookSources.nodes(items(.node))
        entries += LogbookSources.restarts(pods: items(.pod), topology: topology)
        // The raw workload lists already carry their field managers.
        for kind in [ResourceKind.deployment, .statefulSet, .daemonSet] {
            entries += LogbookSources.configEdits(LogbookSources.editRecords(in: items(kind)), kind: kind)
        }
        for source in sources {
            guard let result = results[source] else { continue }
            snapshot.problems += result.problems
            switch result.payload {
            case .records(let records): if case .edits(let kind) = source { entries += LogbookSources.configEdits(records, kind: kind) }
            case .helm(let helm): entries += helm
            case .apps(let apps): entries += LogbookSources.gitops(related(apps, to: namespace, topology: topology))
            default: break
            }
        }
        snapshot.entries = entries
        if case .events(let events)? = results[.list(.event)]?.payload { snapshot.events = events }
        return snapshot
    }

    private static func name(_ kind: ResourceKind) -> String { kind.kind + (kind.kind.hasSuffix("s") ? "es" : "s") }

    private static func problem(_ source: String, _ error: any Error) throws -> LogbookProblem {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        let message: String
        switch error {
        case KubeError.forbidden: message = "You are not allowed to list them."
        case KubeError.notFound: message = "This cluster does not serve them."
        case let e as KubeError: message = LogbookText.clean(e.summary, limit: 200)
        default: message = LogbookText.clean(error.localizedDescription, limit: 200)
        }
        return LogbookProblem(source: source, message: message)
    }

    private static func cut(_ source: String, _ count: Int) -> LogbookProblem {
        LogbookProblem(source: source, message: "Only the first \(count) were read.")
    }

    /// What a namespace's view shows of a cluster-wide list: apps in it, deploying into it or managing something in it.
    static func related(_ apps: [GitOpsApp], to namespace: String?, topology: LogbookTopology) -> [GitOpsApp] {
        guard let namespace else { return apps }
        return apps.filter { app in
            app.namespace == namespace || LogbookSources.namespaces(of: app).contains(namespace)
                || topology.workloads(managedBy: LogbookTopology.gitopsID(kind: app.kind.kind, namespace: app.namespace, name: app.name))
                    .contains { $0.namespace == namespace }
        }
    }

    private struct Paged<T: Sendable>: Sendable {
        var items: [T] = []
        var problems: [LogbookProblem] = []
        var forbidden = false
    }

    /// Follows `metadata.continue` up to the cap. A page that fails after others keeps what was read and says so.
    private static func pages<T: Sendable>(_ source: String, maxItems: Int,
                                           page: (String?, Int) async throws -> (items: [T], read: Int, next: String?)) async throws -> Paged<T> {
        var out = Paged<T>()
        var token: String?
        var read = 0
        do {
            repeat {
                try Task.checkCancellation()
                let result = try await page(token, min(pageSize, maxItems - read))
                out.items += result.items
                read += result.read
                token = result.next.flatMap { $0.isEmpty ? nil : $0 }
            } while token != nil && read < maxItems
        } catch {
            out.problems = [try problem(source, error)]
            if case KubeError.forbidden = error { out.forbidden = true }
            return out
        }
        if token != nil { out.problems = [cut(source, read)] }
        return out
    }

    /// `reduce` runs on each page as it arrives, so whole objects are never collected.
    private static func list<T: Sendable>(_ kind: ResourceKind, _ reads: LogbookReads, _ namespace: String?, _ maxItems: Int,
                                          reduce: @Sendable (JSONValue) -> T?) async throws -> Paged<T> {
        try await pages(name(kind), maxItems: maxItems) { token, limit in
            let list = try await reads.listRaw(kind, kind.namespaced ? namespace : nil, ListOptions(limit: limit, continueToken: token))
            let items = list["items"]?.arrayValue ?? []
            return (items.compactMap(reduce), items.count, list.value(at: "metadata.continue")?.stringValue)
        }
    }

    private static func read(_ source: Source, reads: LogbookReads, namespace: String?, maxItems: Int) async throws -> Result {
        switch source {
        case .list(.event):
            let paged = try await list(.event, reads, namespace, maxItems, reduce: LogbookTrim.event)
            return Result(source: source, payload: .events(paged.items), problems: paged.problems)
        case .list(let kind):
            let paged = try await list(kind, reads, namespace, maxItems, reduce: LogbookTrim.object)
            return Result(source: source, payload: .items(paged.items), problems: paged.problems)
        case .edits(let kind):
            let paged = try await pages("\(kind.kind) edits", maxItems: maxItems) { token, limit in
                let page = try await reads.listEdits(kind, namespace, token, limit)
                return (page.items, page.items.count, page.continueToken)
            }
            return Result(source: source, payload: .records(paged.items), problems: paged.problems)
        case .helm:
            return try await helm(reads, namespace: namespace, maxItems: maxItems)
        case .gitops:
            return try await gitops(reads, namespace: namespace, maxItems: maxItems)
        }
    }

    /// One capped request per storage kind (the catalog asks for Secrets, then ConfigMaps).
    private static func helm(_ reads: LogbookReads, namespace: String?, maxItems: Int) async throws -> Result {
        let created = Mutex<[String: Date]>([:])
        let cutAt = Mutex<Int?>(nil)
        do {
            let lister = reads.listMetadata
            let listing = try await HelmReleaseCatalog.load(list: { kind, namespace, selector in
                let list = try await lister(kind, namespace, selector, maxItems)
                if list.continueToken != nil { cutAt.withLock { $0 = list.items.count } }
                created.withLock { dates in
                    for meta in list.items { dates["\(meta.namespace ?? "")/\(meta.name)"] = meta.creationTimestamp }
                }
                return list
            }, namespace: namespace)
            if listing.failure != nil {
                return Result(source: .helm, payload: .nothing, problems: [LogbookProblem(source: "Helm releases", message: "You are not allowed to list them.")])
            }
            let problems = cutAt.withLock { $0 }.map { [LogbookProblem(source: "Helm releases", message: "Only \($0) records were read, so some releases or revisions are missing.")] }
            return Result(source: .helm, payload: .helm(LogbookSources.helm(listing.releases, created: created.withLock { $0 })), problems: problems ?? [])
        } catch {
            return Result(source: .helm, payload: .nothing, problems: [try problem("Helm releases", error)])
        }
    }

    /// Apps usually live in their tool's namespace, not in the one they deploy to, so they are listed across the cluster; when
    /// that is not allowed, only the selected namespace's are, and that is said.
    private static func gitops(_ reads: LogbookReads, namespace: String?, maxItems: Int) async throws -> Result {
        let detection: GitOpsDetection
        do { detection = GitOpsDetection.detect(try await reads.discovery()) }
        catch { return Result(source: .gitops, payload: .nothing, problems: [try problem("GitOps", error)]) }
        var apps: [GitOpsApp] = []
        var problems: [LogbookProblem] = []
        for kind in detection.appKinds {
            let app: @Sendable (JSONValue) -> GitOpsApp? = { GitOpsApp(raw: $0, kind: kind) }
            var paged = try await list(kind, reads, nil, maxItems, reduce: app)
            if paged.forbidden, paged.items.isEmpty, let namespace, kind.namespaced {
                paged = try await list(kind, reads, namespace, maxItems, reduce: app)
                if !paged.forbidden {
                    paged.problems.append(LogbookProblem(source: name(kind), message: "You may not list them in every namespace; only those in \(namespace) were read."))
                }
            }
            apps += paged.items
            problems += paged.problems
        }
        return Result(source: .gitops, payload: .apps(apps), problems: problems)
    }
}
