import Foundation
import Testing
import WheelhouseKit
@testable import WheelhouseMac

@MainActor @Suite("Spyglass pane")
struct SpyglassPaneTests {
    @Test func compareWithStartsFromTheObject() {
        let ref = ResourceRef(clusterID: "c", kind: .deployment, namespace: "shop", name: "api")
        #expect(SpyglassOpener.offers(ref))
        #expect(!SpyglassOpener.offers(ResourceRef(clusterID: "c", kind: .secret, namespace: "shop", name: "api")))
        let scope = SpyglassOpener.scope(for: ref)
        #expect(scope.left == "c" && scope.right == nil && scope.leftNamespace == "shop" && scope.object == ref)
        #expect(!SpyglassModel.isComplete(scope))
    }

    @Test func aScopeIsCompleteWithBothClustersAndNamespaces() {
        #expect(SpyglassModel.isComplete(SpyglassScope(left: "c", right: "c", leftNamespace: "a", rightNamespace: "b")))
        #expect(!SpyglassModel.isComplete(SpyglassScope(left: "c", right: "d", leftNamespace: "a")))
        #expect(!SpyglassModel.isComplete(SpyglassScope(left: "c", leftNamespace: "a", rightNamespace: "b")))
    }

    @Test func onlyDifferencesKeepsWhatCouldNotBeCompared() {
        let rows = SpyglassRow.Status.allCases.enumerated().map { index, status in
            SpyglassRow(kind: .configMap, name: "n\(index)", status: status, summary: "", left: nil, right: nil)
        }
        let visible = SpyglassModel.visible(rows, onlyDifferences: true, search: "")
        #expect(visible.map(\.status) == [.different, .onlyLeft, .onlyRight, .notCompared])
        #expect(SpyglassModel.visible(rows, onlyDifferences: false, search: "n0").count == 1)
    }

    @Test func aRowThatWasNotComparedIsNeverCalledOneSided() async {
        #expect(SpyglassDiffView.headline(hasLeft: true, hasRight: false, unread: "The other side could not be read: Not permitted")
                == "The other side could not be read: Not permitted")
        #expect(SpyglassDiffView.headline(hasLeft: false, hasRight: false, unread: "Neither side could be read: x") == "Neither side could be read: x")
        #expect(SpyglassDiffView.headline(hasLeft: true, hasRight: false, unread: nil) == "Only on the left side")
        let secret = SpyglassDocument(object: ["kind": "Secret", "metadata": ["name": "s"], "data": ["k": "dg=="]])
        let detail = await SpyglassDiffView.detail(secret, nil, options: SpyglassOptions(), unread: true)
        #expect(detail.keys?.map(\.state) == [.notCompared])
    }

    @Test func theRowsFollowTheSwitchesAndNeverACancelledRun() async throws {
        let registry = ClusterRegistry.preview()
        let cluster = try #require(registry.clusters.first)
        let scope = SpyglassScope(left: cluster.id, right: cluster.id, leftNamespace: "default", rightNamespace: "default")
        let model = SpyglassModel()
        await model.load(scope, registry: registry)
        #expect(model.phase == .loading && model.generation > 0)
        await model.compare(options: SpyglassOptions(ignoreEnvironment: false))
        #expect(model.phase == .loaded && model.comparedOptions == SpyglassOptions(ignoreEnvironment: false))
        await model.compare(options: SpyglassOptions())
        #expect(model.comparedOptions == SpyglassOptions())

        let second = SpyglassModel()
        await second.load(scope, registry: registry)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await second.compare(options: SpyglassOptions())
        }
        await cancelled.value
        #expect(second.phase == .loading && second.rows.isEmpty)

        let third = SpyglassModel()
        let run = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await third.load(scope, registry: registry)
        }
        await run.value
        #expect(third.phase != .loaded && third.generation == 0)
    }

    @Test func oneVisitReadsOnlySoManyReleases() async {
        let client = ManyReleasesClient(count: 7)
        let config = ClusterConfig(name: "many", server: URL(string: "https://many.test:6443")!)
        let model = ReleasesModel(session: ClusterSession(config: config, client: client), services: ChartRoomServices(releaseCache: DecodedReleaseCache()))
        model.visitLimit = 3
        model.beginVisit()
        await model.load()
        await model.resolveCharts()
        await model.resolveCharts()
        #expect(client.reads == 3 && model.stoppedAtLimit)
        #expect(model.unreadable.count == 3)
    }

    @Test func partialReadsAreSaid() {
        var side = SpyglassSide()
        side.failures[.secret] = "Not permitted"
        side.truncated = [.configMap]
        #expect(SpyglassModel.notices(side) == ["Secret not read: Not permitted", "ConfigMap: only part of the list is shown (limit reached)"])
        for kind in SpyglassKind.allCases { side.failures[kind] = "Unreachable: timeout" }
        #expect(SpyglassModel.notices(side) == ["Nothing could be read: Unreachable: timeout"])
    }
}

/// Lists many releases and counts how often a record is read.
private final class ManyReleasesClient: KubeClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let releases: Int
    init(count: Int) { releases = count }
    var reads: Int { lock.withLock { count } }

    func listMetadata(kind: ResourceKind, namespace: String?, labelSelector: String?, limit: Int?) async throws -> ObjectMetadataList {
        let items = kind != .secret ? [] : (0..<releases).map {
            ObjectMeta(name: "sh.helm.release.v1.r\($0).v1", namespace: "n", labels: ["owner": "helm", "name": "r\($0)", "status": "deployed", "version": "1"])
        }
        return ObjectMetadataList(kind: kind, items: items)
    }
    func getRaw(_ kind: ResourceKind, name: String, namespace: String?) async throws -> JSONValue {
        lock.withLock { count += 1 }
        throw KubeError.notFound(message: nil)
    }
    func version() async throws -> KubeVersion { throw KubeError.unsupported("stub") }
    func discovery() async throws -> DiscoveryInfo { DiscoveryInfo(resources: []) }
    func list<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> KubeList<T> { KubeList(items: []) }
    func get<T: KubeObject>(_ type: T.Type, kind: ResourceKind, name: String, namespace: String?) async throws -> T { throw KubeError.unsupported("stub") }
    func listRaw(_ kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> JSONValue { [:] }
    func watch<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: WatchOptions) -> AsyncThrowingStream<WatchEvent<T>, Error> { AsyncThrowingStream { $0.finish() } }
    func create(_ kind: ResourceKind, namespace: String?, name: String?, subresource: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func replace(_ kind: ResourceKind, name: String, namespace: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func patch(_ kind: ResourceKind, name: String, namespace: String?, subresource: String?, patch: KubePatch, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func delete(_ kind: ResourceKind, name: String, namespace: String?, options: DeleteOptions) async throws { throw KubeError.readOnly }
    func logs(namespace: String, pod: String, options: LogOptions) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
    func podMetrics(namespace: String?) async throws -> [PodMetrics] { [] }
    func nodeMetrics() async throws -> [NodeMetrics] { [] }
    func proxyGET(namespace: String, service: String, port: String, path: String, query: [String: String]) async throws -> Data { Data() }
    func execWebSocket(namespace: String, pod: String, options: ExecOptions) throws -> KubeWebSocket { throw KubeError.unsupported("stub") }
    func portForwardWebSocket(namespace: String, pod: String, ports: [Int]) throws -> KubeWebSocket { throw KubeError.unsupported("stub") }
}
