import Foundation
import Synchronization

/// What a namespace comparison reads.
public enum SpyglassKind: String, CaseIterable, Sendable, Identifiable {
    case deployment, statefulSet, daemonSet, cronJob, service, ingress, configMap, secret, autoscaler, networkPolicy, helmRelease

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .helmRelease: "Helm release"
        default: resourceKind?.kind ?? rawValue
        }
    }

    public var resourceKind: ResourceKind? {
        switch self {
        case .deployment: .deployment
        case .statefulSet: .statefulSet
        case .daemonSet: .daemonSet
        case .cronJob: .cronJob
        case .service: .service
        case .ingress: .ingress
        case .configMap: .configMap
        case .secret: .secret
        case .autoscaler: .horizontalPodAutoscaler
        case .networkPolicy: .networkPolicy
        case .helmRelease: nil
        }
    }
}

/// One side of a comparison, as far as it could be read.
public struct SpyglassSide: Sendable {
    /// Documents by kind and name.
    public var objects: [SpyglassKind: [String: SpyglassDocument]] = [:]
    /// Kinds that could not be read, with the reason. Absent objects of these kinds mean nothing.
    public var failures: [SpyglassKind: String] = [:]
    /// Kinds where the cap cut the list: an object missing here may exist on the cluster.
    public var truncated: Set<SpyglassKind> = []
    /// Releases whose record could not be decoded.
    public var unreadableReleases: [String: String] = [:]
    /// The namespace could not be read back, so a mistyped name would look like an empty one.
    public var namespaceUnverified = false

    var isEmpty: Bool { objects.values.allSatisfy(\.isEmpty) }

    /// A side of which nothing was read, for one reason.
    public static func unread(_ reason: String) -> SpyglassSide {
        var side = SpyglassSide()
        for kind in SpyglassKind.allCases { side.failures[kind] = reason }
        return side
    }

    public init() {}

    /// The one reason, when nothing at all could be read.
    public var failure: String? {
        failures.count == SpyglassKind.allCases.count ? failures[.deployment] : nil
    }
}

public struct SpyglassLoader: Sendable {
    public static let pageLimit = 500
    public static let objectCap = 5_000
    public static let releaseCap = 500
    public static let maxInFlight = 4
    public static let byteBudget = 64 * 1024 * 1024
    public static let namespaceLimit = 500

    public var client: any KubeClientProtocol
    public var cluster: ClusterID
    public var cache: DecodedReleaseCache
    /// Requests in flight for this side. Halved by the caller when both sides are one cluster.
    public var width: Int
    var pageLimit = SpyglassLoader.pageLimit
    var objectCap = SpyglassLoader.objectCap
    var byteBudget = SpyglassLoader.byteBudget

    /// What is left of one side's memory budget, shared by the reads that run side by side.
    private final class Budget: Sendable {
        private let left: Mutex<Int>
        init(_ bytes: Int) { left = Mutex(bytes) }
        func take(_ bytes: Int) -> Bool { left.withLock { $0 -= bytes; return $0 >= 0 } }
    }

    public init(client: any KubeClientProtocol, cluster: ClusterID, cache: DecodedReleaseCache = .shared, width: Int = SpyglassLoader.maxInFlight) {
        self.client = client
        self.cluster = cluster
        self.cache = cache
        self.width = max(1, width)
    }

    /// A plain reason a person can act on.
    public static func reason(_ error: Error) -> String {
        switch error {
        case KubeError.forbidden: "Not permitted"
        case KubeError.notFound: "Not served by this cluster"
        case let e as KubeError: e.summary
        default: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case KubeError.cancelled = error { return true }
        return Task.isCancelled
    }

    private enum Loaded: Sendable {
        case objects(SpyglassKind, [String: SpyglassDocument], truncated: Bool)
        case failed(SpyglassKind, String)
    }

    public static func missingNamespace(_ name: String) -> String { "There is no namespace named \(name)" }

    /// One page of namespace names for a picker, and whether there are more.
    public func namespaceNames() async throws -> (names: [String], more: Bool) {
        let page = try await client.list(Unstructured.self, kind: .namespace, namespace: nil, options: ListOptions(limit: Self.namespaceLimit))
        return (page.items.prefix(Self.namespaceLimit).map(\.metadata.name).sorted(), !(page.metadata.continue ?? "").isEmpty)
    }

    /// nil when it cannot be told.
    private func exists(namespace: String) async throws -> Bool? {
        do {
            _ = try await client.getRaw(.namespace, name: namespace, namespace: nil)
            return true
        } catch KubeError.notFound {
            return false
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            return nil
        }
    }

    /// One side, always with an answer: a read that ends early without the run being cancelled is a side that was not read,
    /// never an empty one.
    public func side(_ name: String) async -> SpyglassSide {
        do { return try await namespace(name) }
        catch { return .unread(Task.isCancelled ? "Cancelled" : "The read was interrupted") }
    }

    public func namespace(_ namespace: String) async throws -> SpyglassSide {
        let found = try await exists(namespace: namespace)
        if found == false { return .unread(Self.missingNamespace(namespace)) }
        var side = SpyglassSide()
        side.namespaceUnverified = found == nil
        let budget = Budget(byteBudget)
        let kinds = SpyglassKind.allCases.filter { $0 != .helmRelease }
        try await withThrowingTaskGroup(of: Loaded.self) { group in
            var next = 0
            func launch() {
                guard next < kinds.count else { return }
                let kind = kinds[next]
                next += 1
                group.addTask { try await self.load(kind, namespace: namespace, budget: budget) }
            }
            for _ in 0..<width { launch() }
            while let result = try await group.next() {
                switch result {
                case .objects(let kind, let objects, let truncated):
                    side.objects[kind] = objects
                    if truncated { side.truncated.insert(kind) }
                case .failed(let kind, let reason):
                    side.failures[kind] = reason
                }
                launch()
            }
        }
        // After the lists, so the release reads do not add to the requests in flight.
        try await releases(namespace: namespace, into: &side, budget: budget)
        try Task.checkCancellation()
        return side
    }

    private func load(_ kind: SpyglassKind, namespace: String, budget: Budget) async throws -> Loaded {
        guard let resource = kind.resourceKind else { return .failed(kind, "Not a resource") }
        var documents: [String: SpyglassDocument] = [:]
        var token: String?
        var seen = 0
        do {
            repeat {
                try Task.checkCancellation()
                // Release records are Secrets too; they are compared as releases and their payload is not fetched here.
                let options = ListOptions(fieldSelector: kind == .secret ? "type!=helm.sh/release.v1" : nil,
                                          limit: pageLimit, continueToken: token)
                let page = try await client.list(Unstructured.self, kind: resource, namespace: namespace, options: options)
                for item in page.items {
                    guard seen < objectCap else { return .objects(kind, documents, truncated: true) }
                    seen += 1
                    guard !Self.isGenerated(item, kind: kind) else { continue }
                    var object = item.raw
                    // Items of a list carry no kind of their own.
                    object["apiVersion"] = .string(resource.apiVersion)
                    object["kind"] = .string(resource.kind)
                    let document = SpyglassDocument(object: object)
                    guard budget.take(document.byteCount) else { return .objects(kind, documents, truncated: true) }
                    documents[item.metadata.name] = document
                }
                token = page.metadata.continue.flatMap { $0.isEmpty ? nil : $0 }
                if token != nil, seen >= objectCap { return .objects(kind, documents, truncated: true) }
            } while token != nil
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            return .failed(kind, Self.reason(error))
        }
        return .objects(kind, documents, truncated: false)
    }

    /// Objects the cluster writes by itself, under names that differ everywhere.
    static func isGenerated(_ item: Unstructured, kind: SpyglassKind) -> Bool {
        switch kind {
        case .configMap: item.metadata.name == "kube-root-ca.crt"
        case .secret:
            ["kubernetes.io/service-account-token", "helm.sh/release.v1"].contains(item.raw["type"]?.stringValue ?? "")
        default: false
        }
    }

    private enum Release: Sendable { case document(String, SpyglassDocument), unreadable(String, String) }

    private func releases(namespace: String, into side: inout SpyglassSide, budget: Budget) async throws {
        let listing: HelmReleaseListing
        do {
            listing = try await HelmReleaseCatalog.load(client: client, namespace: namespace)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            side.failures[.helmRelease] = Self.reason(error)
            return
        }
        if listing.failure != nil {
            side.failures[.helmRelease] = "Not permitted"
            return
        }
        let releases = Array(listing.releases.prefix(Self.releaseCap))
        if listing.releases.count > releases.count { side.truncated.insert(.helmRelease) }
        let reader = HelmReleaseReader(client: client, cluster: cluster, cache: cache)
        var documents: [String: SpyglassDocument] = [:]
        try await withThrowingTaskGroup(of: Release.self) { group in
            var next = 0
            func launch() {
                guard next < releases.count else { return }
                let summary = releases[next]
                next += 1
                group.addTask {
                    do {
                        let release = try await reader.read(summary.current)
                        return .document(summary.name, SpyglassDocument(release: summary.name, chart: release.chart.metadata.name,
                                                                        version: release.chart.metadata.version,
                                                                        appVersion: release.chart.metadata.appVersion, values: release.config))
                    } catch {
                        if Self.isCancellation(error) { throw CancellationError() }
                        return .unreadable(summary.name, Self.reason(error))
                    }
                }
            }
            for _ in 0..<width { launch() }
            while let result = try await group.next() {
                switch result {
                case .document(let name, let document):
                    if budget.take(document.byteCount) { documents[name] = document } else { side.truncated.insert(.helmRelease) }
                case .unreadable(let name, let reason): side.unreadableReleases[name] = reason
                }
                launch()
            }
        }
        side.objects[.helmRelease] = documents
    }

    /// One object; nil when the cluster does not have it.
    public func object(_ kind: ResourceKind, name: String, namespace: String?) async throws -> SpyglassDocument? {
        do {
            var object = try await client.getRaw(kind, name: name, namespace: kind.namespaced ? namespace : nil)
            object["apiVersion"] = .string(kind.apiVersion)
            object["kind"] = .string(kind.kind)
            return SpyglassDocument(object: object)
        } catch KubeError.notFound {
            if kind.namespaced, let namespace, try await exists(namespace: namespace) == false {
                throw KubeError.unsupported(Self.missingNamespace(namespace))
            }
            return nil
        }
    }
}
