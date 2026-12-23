import Foundation
import Synchronization

// MARK: - Options & value types

public struct KubeVersion: Codable, Hashable, Sendable {
    public var major: String?
    public var minor: String?
    public var gitVersion: String
    public var platform: String?
    public var buildDate: String?
}

public struct ListOptions: Hashable, Sendable {
    public var labelSelector: String?
    public var fieldSelector: String?
    public var limit: Int?
    public var resourceVersion: String?
    /// `metadata.continue` of the previous page.
    public var continueToken: String?
    public init(labelSelector: String? = nil, fieldSelector: String? = nil, limit: Int? = nil, resourceVersion: String? = nil,
                continueToken: String? = nil) {
        self.labelSelector = labelSelector
        self.fieldSelector = fieldSelector
        self.limit = limit
        self.resourceVersion = resourceVersion
        self.continueToken = continueToken
    }
}

public struct WatchOptions: Hashable, Sendable {
    public var labelSelector: String?
    public var fieldSelector: String?
    public var resourceVersion: String?
    public var timeoutSeconds: Int
    public init(labelSelector: String? = nil, fieldSelector: String? = nil, resourceVersion: String? = nil, timeoutSeconds: Int = 290) {
        self.labelSelector = labelSelector
        self.fieldSelector = fieldSelector
        self.resourceVersion = resourceVersion
        self.timeoutSeconds = timeoutSeconds
    }
}

public enum WatchEvent<T: Sendable>: Sendable {
    case added(T)
    case modified(T)
    case deleted(T)
    case bookmark(resourceVersion: String)
}

public enum PropagationPolicy: String, Sendable { case foreground = "Foreground", background = "Background", orphan = "Orphan" }

public struct DeleteOptions: Hashable, Sendable {
    public var propagation: PropagationPolicy?
    public var gracePeriodSeconds: Int?
    public var dryRun: Bool
    public init(propagation: PropagationPolicy? = .background, gracePeriodSeconds: Int? = nil, dryRun: Bool = false) {
        self.propagation = propagation
        self.gracePeriodSeconds = gracePeriodSeconds
        self.dryRun = dryRun
    }
}

public struct MutationOptions: Hashable, Sendable {
    public var dryRun: Bool
    public var fieldManager: String
    public var force: Bool
    public init(dryRun: Bool = false, fieldManager: String = "wheelhouse", force: Bool = false) {
        self.dryRun = dryRun
        self.fieldManager = fieldManager
        self.force = force
    }
}

/// Patch flavours supported by the API server.
public enum KubePatch: Sendable {
    case merge(JSONValue)
    case strategicMerge(JSONValue)
    case json([JSONValue])
    /// Server-side apply with a full (or partial) object body.
    case apply(JSONValue)

    public var contentType: String {
        switch self {
        case .merge: "application/merge-patch+json"
        case .strategicMerge: "application/strategic-merge-patch+json"
        case .json: "application/json-patch+json"
        case .apply: "application/apply-patch+yaml"
        }
    }
    public var body: JSONValue {
        switch self {
        case .merge(let v), .strategicMerge(let v), .apply(let v): v
        case .json(let ops): .array(ops)
        }
    }
}

public struct LogOptions: Hashable, Sendable {
    public var container: String?
    public var follow: Bool
    public var previous: Bool
    public var timestamps: Bool
    public var tailLines: Int?
    public var sinceSeconds: Int?
    public var limitBytes: Int?
    /// RFC 3339 timestamp; only lines at or after it (used by the non-follow polling fallback). Exclusive with `sinceSeconds`.
    public var sinceTime: String?
    public init(container: String? = nil, follow: Bool = false, previous: Bool = false, timestamps: Bool = false,
                tailLines: Int? = 500, sinceSeconds: Int? = nil, limitBytes: Int? = nil, sinceTime: String? = nil) {
        self.sinceTime = sinceTime
        self.container = container
        self.follow = follow
        self.previous = previous
        self.timestamps = timestamps
        self.tailLines = tailLines
        self.sinceSeconds = sinceSeconds
        self.limitBytes = limitBytes
    }
}

public struct ExecOptions: Hashable, Sendable {
    public var container: String?
    public var command: [String]
    public var tty: Bool
    public var stdin: Bool
    public init(container: String? = nil, command: [String] = ["/bin/sh"], tty: Bool = true, stdin: Bool = true) {
        self.container = container
        self.command = command
        self.tty = tty
        self.stdin = stdin
    }
}

/// Thin Sendable wrapper over a connected `URLSessionWebSocketTask` plus the negotiated subprotocol candidates.
public final class KubeWebSocket: @unchecked Sendable {
    public let task: URLSessionWebSocketTask
    /// Subprotocols offered, in preference order (e.g. `v5.channel.k8s.io`, `v4.channel.k8s.io`).
    public let offeredProtocols: [String]
    /// The certificate rejection (if any) recorded for this socket's upgrade request, so callers can report
    /// "untrusted certificate" instead of a bare cancellation.
    public let tlsFailure: @Sendable () -> TLSFailureInfo?
    /// Why the client certificate could not be presented, if the server asked for one.
    public let identityFailure: @Sendable () -> String?
    /// The server asked for a client certificate and the cluster has none configured.
    public let clientCertificateMissing: @Sendable () -> Bool
    private let keepAlive = Mutex<Task<Void, Never>?>(nil)

    public init(task: URLSessionWebSocketTask, offeredProtocols: [String], tlsFailure: @escaping @Sendable () -> TLSFailureInfo? = { nil }, identityFailure: @escaping @Sendable () -> String? = { nil }, clientCertificateMissing: @escaping @Sendable () -> Bool = { false }) {
        self.identityFailure = identityFailure
        self.clientCertificateMissing = clientCertificateMissing
        self.task = task
        self.offeredProtocols = offeredProtocols
        self.tlsFailure = tlsFailure
    }
    /// Subprotocol selected by the server (from the upgrade response); valid after the socket opened.
    public var negotiatedProtocol: String? {
        (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")
    }
    public func resume() {
        task.resume()
        let ping = Task { [task] in
            // Idle shells and port-forward tunnels would otherwise be dropped by NATs and load balancers.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, task.state == .running else { return }
                task.sendPing { _ in }
            }
        }
        keepAlive.withLock { $0?.cancel(); $0 = ping }
    }
    public func send(_ data: Data) async throws { try await task.send(.data(data)) }
    public func receive() async throws -> URLSessionWebSocketTask.Message { try await task.receive() }
    public func close(code: URLSessionWebSocketTask.CloseCode = .normalClosure) {
        keepAlive.withLock { $0?.cancel(); $0 = nil }
        task.cancel(with: code, reason: nil)
    }
    deinit { keepAlive.withLock { $0?.cancel() } }
}

// MARK: - Discovery

public struct APIResource: Codable, Hashable, Sendable {
    public var name: String
    public var singularName: String?
    public var namespaced: Bool
    public var kind: String
    public var verbs: [String]
    public var shortNames: [String]?
    public var group: String?
    public var version: String?
}

public struct DiscoveryInfo: Codable, Hashable, Sendable {
    public var fetchedAt: Date
    public var resources: [APIResource]
    /// Every `group/version` the server serves (`v1` for the core group), not only the preferred ones that `resources` lists.
    /// Nil when the client does not report it.
    public var groupVersions: [String]?

    public init(fetchedAt: Date = Date(), resources: [APIResource], groupVersions: [String]? = nil) {
        self.fetchedAt = fetchedAt
        self.resources = resources
        self.groupVersions = groupVersions
    }

    /// Top-level resources (no subresources like `pods/log`).
    public var topLevel: [APIResource] { resources.filter { !$0.name.contains("/") } }

    /// Kinds the cluster serves that are not built in — i.e. custom resources.
    public var customKinds: [ResourceKind] {
        let builtIn = Set(ResourceKind.builtIn.map { "\($0.group)/\($0.plural)" })
        return topLevel.compactMap { r in
            guard let version = r.version, let group = r.group, !group.isEmpty,
                  !builtIn.contains("\(group)/\(r.name)"), r.verbs.contains("list") else { return nil }
            return .custom(group: group, version: version, kind: r.kind, plural: r.name, namespaced: r.namespaced)
        }
    }

    public func supports(_ kind: ResourceKind) -> Bool {
        resources.contains { $0.name == kind.plural && ($0.group ?? "") == kind.group }
    }
}

// MARK: - Protocol

/// The single abstraction over a cluster API. Implemented by ``LiveKubeClient`` and ``DemoKubeClient``.
///
/// Mutating calls on a read-only cluster throw ``KubeError/readOnly`` before any request is made.
public protocol KubeClientProtocol: Sendable {
    func version() async throws -> KubeVersion
    func discovery() async throws -> DiscoveryInfo

    // Reads
    func list<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> KubeList<T>
    func get<T: KubeObject>(_ type: T.Type, kind: ResourceKind, name: String, namespace: String?) async throws -> T
    func listRaw(_ kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> JSONValue
    func getRaw(_ kind: ResourceKind, name: String, namespace: String?) async throws -> JSONValue
    func watch<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: WatchOptions) -> AsyncThrowingStream<WatchEvent<T>, Error>

    // Mutations
    /// Creates an object, or posts a subresource (e.g. `pods/eviction`) when `subresource` and `name` are given.
    func create(_ kind: ResourceKind, namespace: String?, name: String?, subresource: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue
    func replace(_ kind: ResourceKind, name: String, namespace: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue
    func patch(_ kind: ResourceKind, name: String, namespace: String?, subresource: String?, patch: KubePatch, options: MutationOptions) async throws -> JSONValue
    func delete(_ kind: ResourceKind, name: String, namespace: String?, options: DeleteOptions) async throws

    // Streams
    func logs(namespace: String, pod: String, options: LogOptions) -> AsyncThrowingStream<String, Error>

    // Metrics
    func podMetrics(namespace: String?) async throws -> [PodMetrics]
    func nodeMetrics() async throws -> [NodeMetrics]
    /// GET through the API server service proxy, e.g. Prometheus `/api/v1/query_range`.
    func proxyGET(namespace: String, service: String, port: String, path: String, query: [String: String]) async throws -> Data

    // Metadata-only reads and generalised proxy (M1a seams: defaults throw `.unsupported`; Demo stubs work;
    // `LiveKubeClient+Metadata.swift` (M6a) and `LiveKubeClient+Proxy.swift` (M9) provide the live implementations).
    /// Lists only `metadata` (`Accept: application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1`).
    func listMetadata(kind: ResourceKind, namespace: String?, labelSelector: String?, limit: Int?) async throws -> ObjectMetadataList
    /// One page of the Compass index: name, namespace, labels and first owner only. Annotations and every other field are never decoded
    /// (an applied Secret carries its whole data in `last-applied-configuration`). `continueToken` continues a previous page.
    func listCompassPage(kind: ResourceKind, namespace: String?, continueToken: String?, limit: Int) async throws -> CompassMetadataPage
    /// One page of names and `managedFields` writes (manager, time, status-only or not), metadata-only (M15 Logbook).
    func listEditRecords(kind: ResourceKind, namespace: String?, continueToken: String?, limit: Int) async throws -> EditRecordPage
    /// Any HTTP method through the API server service proxy (generalised ``proxyGET(namespace:service:port:path:query:)``).
    func proxyRequest(method: String, namespace: String, service: String, port: String, path: String, query: [String: String],
                      headers: [String: String], body: Data?) async throws -> ProxyResponse

    /// GET of an OpenAPI v3 document: `/openapi/v3` or `/openapi/v3/<group-version>[?hash=…]` (M7). Any other path is refused.
    func openAPIDocument(path: String) async throws -> Data

    /// A fixed set of read-only telemetry documents that are not API objects (M15). See ``ClusterTelemetry``.
    func telemetry(_ request: ClusterTelemetry) async throws -> Data

    /// Runs the asynchronous part of authentication (an exec credential plugin) before the synchronous socket builders below.
    /// `ExecSession.start` and the port-forward pump call it first. Default: no-op.
    func prepareStreaming() async throws

    // Sockets (protocols are implemented by feature code)
    func execWebSocket(namespace: String, pod: String, options: ExecOptions) throws -> KubeWebSocket
    func portForwardWebSocket(namespace: String, pod: String, ports: [Int]) throws -> KubeWebSocket
}

/// Result of ``KubeClientProtocol/listMetadata(kind:namespace:labelSelector:limit:)``.
public struct ObjectMetadataList: Sendable {
    public var kind: ResourceKind
    public var items: [ObjectMeta]
    public var resourceVersion: String?
    /// Continue token when `limit` cut the list short.
    public var continueToken: String?
    public init(kind: ResourceKind, items: [ObjectMeta], resourceVersion: String? = nil, continueToken: String? = nil) {
        self.kind = kind
        self.items = items
        self.resourceVersion = resourceVersion
        self.continueToken = continueToken
    }
}

/// One object of the Compass metadata index: identity, labels and owner. Nothing else is ever read.
public struct CompassMetadataItem: Sendable, Hashable {
    public var name: String
    public var namespace: String?
    public var labels: [String: String]
    public var ownerKind: String?
    public var ownerName: String?
    public init(name: String, namespace: String? = nil, labels: [String: String] = [:], ownerKind: String? = nil, ownerName: String? = nil) {
        self.name = name
        self.namespace = namespace
        self.labels = labels
        self.ownerKind = ownerKind
        self.ownerName = ownerName
    }
}

/// Result of ``KubeClientProtocol/listCompassPage(kind:namespace:continueToken:limit:)``.
public struct CompassMetadataPage: Sendable {
    public var items: [CompassMetadataItem]
    public var continueToken: String?
    public init(items: [CompassMetadataItem], continueToken: String? = nil) {
        self.items = items
        self.continueToken = continueToken
    }
}

/// Result of ``KubeClientProtocol/proxyRequest(method:namespace:service:port:path:query:headers:body:)``.
public struct ProxyResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data
    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

// MARK: - Seam defaults

public extension KubeClientProtocol {
    func prepareStreaming() async throws {}
    func openAPIDocument(path: String) async throws -> Data {
        throw KubeError.unsupported("OpenAPI schemas are not available for this client.")
    }
    func telemetry(_ request: ClusterTelemetry) async throws -> Data {
        throw KubeError.unsupported("Telemetry is not available for this client.")
    }
    func listMetadata(kind: ResourceKind, namespace: String?, labelSelector: String?, limit: Int?) async throws -> ObjectMetadataList {
        throw KubeError.unsupported("Metadata-only listing is not available for this client.")
    }
    /// Default: unsupported. A client that is not live (and is not the Demo client) has no metadata-only page, and Compass never
    /// falls back to a full list for it.
    func listCompassPage(kind: ResourceKind, namespace: String?, continueToken: String?, limit: Int) async throws -> CompassMetadataPage {
        throw KubeError.unsupported("Metadata-only paging is not available for this client.")
    }
    func listEditRecords(kind: ResourceKind, namespace: String?, continueToken: String?, limit: Int) async throws -> EditRecordPage {
        throw KubeError.unsupported("Edit times are not available for this cluster.")
    }
    func proxyRequest(method: String, namespace: String, service: String, port: String, path: String, query: [String: String],
                      headers: [String: String], body: Data?) async throws -> ProxyResponse {
        throw KubeError.unsupported("Proxy requests are not available for this client.")
    }
}

// MARK: - Typed conveniences

public extension KubeClientProtocol {
    func list<T: KubeObject>(_ type: T.Type, namespace: String? = nil, options: ListOptions = ListOptions()) async throws -> KubeList<T> {
        try await list(type, kind: T.resourceKind, namespace: namespace, options: options)
    }
    func get<T: KubeObject>(_ type: T.Type, name: String, namespace: String? = nil) async throws -> T {
        try await get(type, kind: T.resourceKind, name: name, namespace: namespace)
    }
    func watch<T: KubeObject>(_ type: T.Type, namespace: String? = nil, options: WatchOptions = WatchOptions()) -> AsyncThrowingStream<WatchEvent<T>, Error> {
        watch(type, kind: T.resourceKind, namespace: namespace, options: options)
    }
    func create(_ kind: ResourceKind, namespace: String?, body: JSONValue, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        try await create(kind, namespace: namespace, name: nil, subresource: nil, body: body, options: options)
    }
    func patch(_ kind: ResourceKind, name: String, namespace: String?, patch: KubePatch, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        try await self.patch(kind, name: name, namespace: namespace, subresource: nil, patch: patch, options: options)
    }
    func logs(namespace: String, pod: String, container: String? = nil, follow: Bool = false) -> AsyncThrowingStream<String, Error> {
        logs(namespace: namespace, pod: pod, options: LogOptions(container: container, follow: follow))
    }

    // MARK: Common actions (each goes through `patch` / `create`, so read-only and dry-run rules apply)

    /// Sets `spec.replicas` through the scale subresource.
    @discardableResult
    func scale(_ kind: ResourceKind, name: String, namespace: String?, replicas: Int, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        try await patch(kind, name: name, namespace: namespace, subresource: "scale",
                        patch: .merge(["spec": ["replicas": .int(replicas)]]), options: options)
    }

    /// Equivalent of `kubectl rollout restart`.
    @discardableResult
    func restartRollout(_ kind: ResourceKind, name: String, namespace: String?, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        let stamp = Date().formatted(.iso8601)
        let body: JSONValue = ["spec": ["template": ["metadata": ["annotations": ["kubectl.kubernetes.io/restartedAt": .string(stamp)]]]]]
        return try await patch(kind, name: name, namespace: namespace, patch: .strategicMerge(body), options: options)
    }

    @discardableResult
    func setCronJobSuspended(name: String, namespace: String, suspended: Bool, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        try await patch(.cronJob, name: name, namespace: namespace, patch: .merge(["spec": ["suspend": .bool(suspended)]]), options: options)
    }

    @discardableResult
    func setNodeUnschedulable(name: String, unschedulable: Bool, options: MutationOptions = MutationOptions()) async throws -> JSONValue {
        try await patch(.node, name: name, namespace: nil, patch: .strategicMerge(["spec": ["unschedulable": unschedulable ? true : .null]]), options: options)
    }

    /// Evicts a pod through the Eviction API (respects PodDisruptionBudgets; throws 429 as `.server`).
    func evict(pod: String, namespace: String, gracePeriodSeconds: Int? = nil, dryRun: Bool = false) async throws {
        var body: JSONValue = [
            "apiVersion": "policy/v1", "kind": "Eviction",
            "metadata": ["name": .string(pod), "namespace": .string(namespace)],
        ]
        // The Eviction body carries its own DeleteOptions; the API server honours the dry-run flag from there.
        var deleteOptions: JSONValue = [:]
        if let g = gracePeriodSeconds { deleteOptions["gracePeriodSeconds"] = .int(g) }
        if dryRun { deleteOptions["dryRun"] = ["All"] }
        if deleteOptions.objectValue?.isEmpty == false { body["deleteOptions"] = deleteOptions }
        _ = try await create(.pod, namespace: namespace, name: pod, subresource: "eviction", body: body, options: MutationOptions(dryRun: dryRun))
    }
}
