import Foundation
import Synchronization
import Testing
@testable import WheelhouseKit

/// A cluster made of fixed lists. Keys are `ResourceKind.plural`; a missing key is an empty list.
final class DrydockFixtureClient: KubeClientProtocol, @unchecked Sendable {
    struct State {
        var lists: [String: [JSONValue]] = [:]
        var errors: [String: KubeError] = [:]
        var requests: [String] = []
        var served: [String] = []
        var stats: [String: Data] = [:]
        var metrics = Data("# TYPE x gauge\n".utf8)
        var version = "v1.31.0"
        /// Served as is instead of the built answer.
        var answers: [String: JSONValue] = [:]
    }
    let state: Mutex<State>
    init(_ configure: (inout State) -> Void = { _ in }) {
        var s = State()
        configure(&s)
        state = Mutex(s)
    }
    var requests: [String] { state.withLock { $0.requests } }

    private func items(_ key: String) throws -> [JSONValue] {
        try state.withLock { s in
            s.requests.append(key)
            if let error = s.errors[key] { throw error }
            return s.lists[key] ?? []
        }
    }

    func version() async throws -> KubeVersion {
        _ = try items("version")
        return KubeVersion(gitVersion: state.withLock { $0.version })
    }
    func discovery() async throws -> DiscoveryInfo {
        _ = try items("discovery")
        return state.withLock { s in
            let managed = s.lists["certificates"] == nil ? [] : [APIResource(name: "certificates", namespaced: true, kind: "Certificate", verbs: ["list"],
                                                                              group: "cert-manager.io", version: "v1")]
            return DiscoveryInfo(resources: managed, groupVersions: s.served)
        }
    }
    func listRaw(_ kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> JSONValue {
        if let answer = state.withLock({ $0.answers[kind.plural] }) { _ = try items(kind.plural); return answer }
        let all = try items(kind.plural).filter { namespace == nil || $0.value(at: "metadata.namespace")?.stringValue == namespace }
        let start = options.continueToken.flatMap(Int.init) ?? 0
        let end = min(all.count, start + (options.limit ?? all.count))
        var metadata: [String: JSONValue] = [:]
        if end < all.count { metadata["continue"] = .string(String(end)) }
        return ["metadata": .object(metadata), "items": .array(Array(all[min(start, end)..<end]))]
    }
    func getRaw(_ kind: ResourceKind, name: String, namespace: String?) async throws -> JSONValue {
        guard let found = try items(kind.plural).first(where: { $0.value(at: "metadata.name")?.stringValue == name
            && $0.value(at: "metadata.namespace")?.stringValue == namespace }) else { throw KubeError.notFound(message: nil) }
        return found
    }
    func listMetadata(kind: ResourceKind, namespace: String?, labelSelector: String?, limit: Int?) async throws -> ObjectMetadataList {
        let metas = try items(kind.plural).compactMap { try? $0["metadata"]?.decode(ObjectMeta.self) }
        return ObjectMetadataList(kind: kind, items: metas)
    }
    func telemetry(_ request: ClusterTelemetry) async throws -> Data {
        switch request {
        case .deprecatedAPIRequests:
            _ = try items("metrics")
            return state.withLock { $0.metrics }
        case .nodeStatsSummary(let node):
            _ = try items("stats/\(node)")
            guard let data = state.withLock({ $0.stats[node] }) else { throw KubeError.forbidden(verb: "get", resource: "nodes/proxy", namespace: nil, message: "no") }
            return data
        }
    }

    func list<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: ListOptions) async throws -> KubeList<T> { throw KubeError.unsupported("list") }
    func get<T: KubeObject>(_ type: T.Type, kind: ResourceKind, name: String, namespace: String?) async throws -> T { throw KubeError.unsupported("get") }
    func watch<T: KubeObject>(_ type: T.Type, kind: ResourceKind, namespace: String?, options: WatchOptions) -> AsyncThrowingStream<WatchEvent<T>, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func create(_ kind: ResourceKind, namespace: String?, name: String?, subresource: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func replace(_ kind: ResourceKind, name: String, namespace: String?, body: JSONValue, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func patch(_ kind: ResourceKind, name: String, namespace: String?, subresource: String?, patch: KubePatch, options: MutationOptions) async throws -> JSONValue { throw KubeError.readOnly }
    func delete(_ kind: ResourceKind, name: String, namespace: String?, options: DeleteOptions) async throws { throw KubeError.readOnly }
    func logs(namespace: String, pod: String, options: LogOptions) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
    func podMetrics(namespace: String?) async throws -> [PodMetrics] { [] }
    func nodeMetrics() async throws -> [NodeMetrics] { [] }
    func proxyGET(namespace: String, service: String, port: String, path: String, query: [String: String]) async throws -> Data { Data() }
    func execWebSocket(namespace: String, pod: String, options: ExecOptions) throws -> KubeWebSocket { throw KubeError.readOnly }
    func portForwardWebSocket(namespace: String, pod: String, ports: [Int]) throws -> KubeWebSocket { throw KubeError.readOnly }
}

let forbidden = KubeError.forbidden(verb: "list", resource: "things", namespace: nil, message: "User cannot list")
let drydockNow = Date(timeIntervalSince1970: 1_800_000_000)

func object(_ name: String, _ namespace: String = "shop", _ rest: [String: JSONValue] = [:], annotations: [String: JSONValue] = [:]) -> JSONValue {
    var out = rest
    out["metadata"] = ["name": .string(name), "namespace": .string(namespace), "annotations": .object(annotations)]
    return .object(out)
}

func certificate(_ dns: [String], days: Double, subject: String = "leaf") -> String {
    DemoCertificate.pem(subject: subject, issuer: "ca", dnsNames: dns, notBefore: drydockNow.addingTimeInterval(-86400), notAfter: drydockNow.addingTimeInterval(days * 86400))
}

/// A TLS Secret as the API returns it. The "key" is assembled here, so no key-shaped text is in the source.
private let privateKeyMarker = ["PRIVATE", "-MATERIAL-", "cafe"].joined()
func tlsSecret(_ name: String, _ pem: String) -> JSONValue {
    let key = Data(privateKeyMarker.utf8).base64EncodedString()
    return object(name, "shop", ["type": "kubernetes.io/tls", "data": ["tls.crt": .string(Data(pem.utf8).base64EncodedString()), "tls.key": .string(key)]],
                  annotations: ["note": .string(privateKeyMarker)])
}

private func helmSecret(_ release: String, manifest: String) throws -> JSONValue {
    let json: JSONValue = ["name": .string(release), "namespace": "shop", "version": 1, "info": ["status": "deployed"],
                           "chart": ["metadata": ["name": "c", "version": "1.0.0"]], "manifest": .string(manifest)]
    let payload = Data(try json.data().base64EncodedString().utf8).base64EncodedString()
    return ["type": "helm.sh/release.v1",
            "metadata": ["name": .string("sh.helm.release.v1.\(release).v1"), "namespace": "shop",
                         "labels": ["owner": "helm", "name": .string(release), "version": "1", "status": "deployed"]],
            "data": ["release": .string(payload)]]
}

struct DrydockUpgradeTests {
    private let target = MinorVersion(1, 25)

    private func cluster() throws -> DrydockFixtureClient {
        let old = try helmSecret("web", manifest: "apiVersion: batch/v1beta1\nkind: CronJob\nmetadata:\n  name: nightly\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: ok\n")
        return DrydockFixtureClient { s in
            s.version = "v1.24.9-gke.1"
            s.served = ["v1", "batch/v1beta1", "policy/v1"]
            s.metrics = Data(#"apiserver_requested_deprecated_apis{group="policy",removed_release="1.25",resource="podsecuritypolicies",version="v1beta1"} 1"#.utf8)
            s.lists["secrets"] = [old]
            s.lists["deployments"] = [object("api", "shop", ["spec": ["replicas": 1]], annotations: [
                "kubectl.kubernetes.io/last-applied-configuration": .string(#"{"apiVersion":"apps/v1beta2","kind":"Deployment","spec":{"token":"ANNOTATION-CONTENT"}}"#)])]
            s.lists["nodes"] = [object("n1", "", ["status": ["nodeInfo": ["kubeletVersion": "v1.21.3"]]])]
            s.lists["poddisruptionbudgets"] = [object("pdb", "shop", ["status": ["disruptionsAllowed": 0, "expectedPods": 2]]),
                                               object("empty", "shop", ["status": ["disruptionsAllowed": 0, "expectedPods": 0]])]
            s.lists["validatingwebhookconfigurations"] = [object("guard", "", ["webhooks": [["name": "v.example.com", "clientConfig": ["service": ["namespace": "shop", "name": "gone"]]],
                                                                                              ["name": "soft.example.com", "failurePolicy": "Ignore", "clientConfig": ["service": ["namespace": "shop", "name": "gone"]]]]])]
        }
    }

    @Test func findsEveryKindOfProblem() async throws {
        let report = await UpgradeCheckLoader.load(client: try cluster(), clusterID: "c", target: target, cache: DecodedReleaseCache(), now: drydockNow)
        #expect(report.current == MinorVersion(1, 24) && report.verdict == .blocked)
        #expect(report.gaps.isEmpty, "\(report.gaps)")
        func found(_ check: UpgradeCheckID) -> [UpgradeFinding] { report.findings.filter { $0.check == check } }
        #expect(found(.servedAPIs).map(\.level) == [.information])
        #expect(found(.helmReleases).map(\.level) == [.blocks] && found(.helmReleases)[0].object.contains("nightly"))
        #expect(found(.liveRequests).map(\.level) == [.fixFirst])
        #expect(found(.lastApplied).map(\.object) == ["Deployment shop/api"])
        #expect(found(.kubeletSkew).count == 1)
        #expect(found(.disruption).filter { $0.level == .fixFirst }.map(\.object) == ["PodDisruptionBudget shop/pdb"])
        #expect(found(.webhooks).count == 1)
        let text = report.markdown(clusterName: "a|b\n# x")
        #expect(!text.contains("ANNOTATION-CONTENT") && !"\(report.findings)".contains("ANNOTATION-CONTENT"))
        #expect(text.contains("a\\|b # x"))
    }

    @Test(arguments: ["version", "discovery", "secrets", "metrics", "deployments", "poddisruptionbudgets", "nodes", "validatingwebhookconfigurations", "services"])
    func aRefusedSourceNeverReadsAsReady(_ source: String) async throws {
        let client = DrydockFixtureClient { s in
            s.served = ["v1"]
            s.lists["nodes"] = [object("n1", "", ["status": ["nodeInfo": ["kubeletVersion": "v1.31.0"]]])]
            s.lists["validatingwebhookconfigurations"] = [object("guard", "", ["webhooks": [["name": "v", "clientConfig": ["service": ["namespace": "shop", "name": "svc"]]]]])]
            s.lists["services"] = [object("svc")]
            s.lists["endpointslices"] = [object("svc-1", "shop", ["endpoints": [["conditions": ["ready": true]]]])]
            s.errors[source] = forbidden
            if source == "secrets" { s.errors["configmaps"] = forbidden }
        }
        let report = await UpgradeCheckLoader.load(client: client, clusterID: "c", cache: DecodedReleaseCache(), now: drydockNow)
        #expect(report.verdict != .ready, "\(source)")
        #expect(!report.gaps.isEmpty)
    }

    @Test func readyNeedsEveryCheckAndAKnownTarget() async {
        let client = DrydockFixtureClient { s in
            s.version = "v1.30.0"
            s.served = ["v1"]
            s.lists["nodes"] = [object("n1", "", ["status": ["nodeInfo": ["kubeletVersion": "v1.30.0"]]])]
        }
        let ready = await UpgradeCheckLoader.load(client: client, clusterID: "c", cache: DecodedReleaseCache(), now: drydockNow)
        #expect(ready.verdict == .ready && ready.target == MinorVersion(1, 31), "\(ready.gaps)")
        let later = await UpgradeCheckLoader.load(client: client, clusterID: "c", target: MinorVersion(1, 33), cache: DecodedReleaseCache(), now: drydockNow)
        #expect(later.verdict == .ready && later.isFinal)
        let last = KubeDeprecations.knownThrough
        #expect(UpgradeReport.targets(current: MinorVersion(1, 30)) == (31...last.minor).map { MinorVersion(1, $0) })
        #expect(UpgradeReport.targets(current: last) == [last.next])
    }

    @Test func listsFollowContinueAndStopAtTheCap() async throws {
        let client = DrydockFixtureClient { s in s.lists["nodes"] = (0..<1201).map { object("n\($0)", "") } }
        let all = try await DrydockReading.pages(.node, client: client, cap: 5000)
        #expect(all.items.count == 1201 && !all.truncated && client.requests.count == 3)
        let capped = try await DrydockReading.pages(.node, client: client, cap: 500)
        #expect(capped.items.count == 500 && capped.truncated)
    }

    @Test func cancellationStopsPaging() async {
        let client = DrydockFixtureClient { s in s.lists["nodes"] = (0..<1201).map { object("n\($0)", "") } }
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return (try? await DrydockReading.pages(.node, client: client, cap: 5000)) == nil
        }
        #expect(await task.value)
        #expect(client.requests.isEmpty)
    }
}

struct DrydockCertificateTests {
    private func cluster(_ configure: (inout DrydockFixtureClient.State) -> Void = { _ in }) -> DrydockFixtureClient {
        DrydockFixtureClient { s in
            s.lists["secrets"] = [tlsSecret("web-tls", certificate(["shop.example.com"], days: 5)), tlsSecret("bad-tls", "nonsense"),
                                  tlsSecret("chain-tls", certificate(["*.example.com"], days: 200) + certificate([], days: 20, subject: "intermediate"))]
            s.lists["ingresses"] = [object("web", "shop", ["spec": ["tls": [["secretName": "web-tls", "hosts": ["shop.example.com", "other.example.com"]],
                                                                             ["secretName": "nowhere", "hosts": ["x.example.com"]]]]])]
            s.lists["apiservices"] = [object("v1.example", "", ["spec": ["caBundle": .string(Data((certificate([], days: -3, subject: "old") + certificate([], days: 900, subject: "new")).utf8).base64EncodedString())]])]
            configure(&s)
        }
    }

    @Test func readsSourcesAndNeverKeepsSecretContent() async {
        let report = await CertificateLoader.load(client: cluster(), clusterID: "c", now: drydockNow)
        func entry(_ name: String) -> CertificateEntry? { report.entries.first { $0.name == name } }
        #expect(entry("web-tls")?.status(now: drydockNow) == .critical && entry("web-tls")?.uncoveredHosts == ["other.example.com"])
        #expect(entry("bad-tls")?.status(now: drydockNow) == .unreadable && entry("bad-tls")?.problem != nil)
        #expect(entry("chain-tls")?.status(now: drydockNow) == .warning && entry("chain-tls")?.intermediate?.subject == "intermediate")
        #expect(entry("nowhere")?.source == .missingSecret)
        #expect(entry("v1.example")?.info?.subject == "new")
        #expect(report.limitations.isEmpty, "\(report.limitations)")
        #expect(!"\(report)".contains(privateKeyMarker) && !"\(report)".contains(Data(privateKeyMarker.utf8).base64EncodedString()))
    }

    @Test(arguments: ["discovery", "secrets", "ingresses", "validatingwebhookconfigurations", "apiservices"])
    func aRefusedSourceIsReportedAndTheOthersStillShow(_ source: String) async {
        let report = await CertificateLoader.load(client: cluster { $0.errors[source] = forbidden }, clusterID: "c", now: drydockNow)
        #expect(!report.limitations.isEmpty)
        #expect(!report.entries.isEmpty)
        if source == "secrets" { #expect(!report.entries.contains { $0.source == .missingSecret }) }
    }

    @Test func certManagerIsPreferredOverItsSecret() async {
        let client = cluster { s in
            s.lists["certificates"] = [object("web", "shop", ["spec": ["secretName": "web-tls", "dnsNames": ["shop.example.com"]],
                                                              "status": ["notAfter": .string(drydockNow.addingTimeInterval(86400 * 60).formatted(.iso8601))]])]
        }
        let report = await CertificateLoader.load(client: client, clusterID: "c", now: drydockNow)
        #expect(!report.entries.contains { $0.source == .tlsSecret && $0.name == "web-tls" })
        let managed = report.entries.first { $0.source == .certManager }
        #expect(managed?.status(now: drydockNow) == .good && managed?.usedBy.map(\.name) == ["web"] && managed?.uncoveredHosts == ["other.example.com"])
        #expect(await CertificateLoader.reread(client: client, source: .certManager, namespace: "shop", name: "web")
                == .endsAt(try! Date(drydockNow.addingTimeInterval(86400 * 60).formatted(.iso8601), strategy: .iso8601)))
    }

    @Test func rereadTellsGoneFromUnreadable() async {
        let client = cluster()
        guard case .endsAt = await CertificateLoader.reread(client: client, source: .tlsSecret, namespace: "shop", name: "web-tls") else { Issue.record("no date"); return }
        #expect(await CertificateLoader.reread(client: client, source: .tlsSecret, namespace: "shop", name: "gone") == .gone)
        #expect(await CertificateLoader.reread(client: cluster { $0.errors["secrets"] = forbidden }, source: .tlsSecret, namespace: "shop", name: "web-tls") == .unreadable)
    }
}

struct DrydockVolumeTests {
    private func stats(_ claim: String, used: Int, time: String) -> Data {
        Data(#"{"pods":[{"volume":[{"pvcRef":{"name":"\#(claim)","namespace":"shop"},"usedBytes":\#(used),"capacityBytes":100,"time":"\#(time)"}]}]}"#.utf8)
    }

    private func cluster() -> DrydockFixtureClient {
        let claim = { (name: String) in object(name, "shop", ["spec": ["storageClassName": "fast", "resources": ["requests": ["storage": "100"]]]]) }
        let pod = { (name: String, claim: String, node: String) in
            object(name, "shop", ["spec": ["nodeName": .string(node), "volumes": [["name": "d", "persistentVolumeClaim": ["claimName": .string(claim)]]]], "status": ["phase": "Running"]])
        }
        let shared = stats("shared", used: 40, time: "2027-01-01T00:00:00Z"), newer = stats("shared", used: 95, time: "2027-01-01T00:05:00Z")
        return DrydockFixtureClient { s in
            s.lists["persistentvolumeclaims"] = [claim("shared"), claim("idle"), claim("dark")]
            s.lists["pods"] = [pod("a", "shared", "n1"), pod("b", "shared", "n2"), pod("c", "dark", "n3")]
            s.stats = ["n1": shared, "n2": newer]
        }
    }

    @Test func newestSampleWinsAndGapsAreNamed() async {
        let report = await VolumeUsageLoader.load(client: cluster(), clusterID: "c", now: drydockNow)
        func entry(_ name: String) -> VolumeEntry? { report.entries.first { $0.claim == name } }
        #expect(entry("shared")?.percent == 95 && entry("shared")?.level == .critical && entry("shared")?.pods == ["a", "b"])
        #expect(entry("idle")?.note == VolumeUsageLoader.notMounted)
        #expect(entry("dark")?.note == "Not known: its node could not be read.")
        #expect(report.limitations.count == 1)
    }

    @Test func refusedListsAreNotAnEmptyCluster() async {
        let client = cluster()
        client.state.withLock { $0.errors["persistentvolumeclaims"] = forbidden }
        #expect(await VolumeUsageLoader.load(client: client, clusterID: "c", now: drydockNow).limitations.count == 1)
        client.state.withLock { $0.errors = ["pods": forbidden] }
        let report = await VolumeUsageLoader.load(client: client, clusterID: "c", now: drydockNow)
        #expect(report.entries.allSatisfy { $0.note != VolumeUsageLoader.notMounted } && !report.limitations.isEmpty)
    }

    @Test func oneClaimReadsOneNode() async {
        let client = cluster()
        let entry = await VolumeUsageLoader.loadClaim(client: client, namespace: "shop", claim: "shared")
        #expect(entry.percent == 40 && client.requests.filter { $0.hasPrefix("stats/") } == ["stats/n1"])
    }
}

struct DrydockWatchTests {
    private func ledger(days: Double, notified: Int? = nil) -> CertificateLedger {
        var l = CertificateLedger()
        l.clusters["c"] = .init(checkedAt: drydockNow, items: [.init(source: .tlsSecret, namespace: "shop", name: "web-tls",
                                                              notAfter: drydockNow.addingTimeInterval(days * 86400), notified: notified)])
        return l
    }

    private func look(_ l: CertificateLedger, at date: Date = drydockNow, reread: CertificateLoader.Reread? = nil, delivered: Bool = true)
        async -> (CertificateLedger, [CertificateWatch.Due], Int) {
        let sent = Mutex<[CertificateWatch.Due]>([])
        let reads = Mutex(0)
        let out = await CertificateWatch.look(l, clusters: ["c"], now: date, reread: { _, item in
            reads.withLock { $0 += 1 }
            return reread ?? .endsAt(item.notAfter)
        }, deliver: { due in
            sent.withLock { $0.append(due) }
            return delivered
        })
        return (out, sent.withLock { $0 }, reads.withLock { $0 })
    }

    @Test func notifiesEachThresholdOnce() async {
        var (l, sent, reads) = await look(ledger(days: 30))
        #expect(sent.isEmpty && reads == 0)
        (l, sent, reads) = await look(ledger(days: 13))
        #expect(sent.map(\.threshold) == [14] && reads == 1)
        (_, sent, reads) = await look(l, at: drydockNow.addingTimeInterval(3600))
        #expect(sent.isEmpty && reads == 0)        // once a day
        (l, sent, _) = await look(l, at: drydockNow.addingTimeInterval(2 * 86400))
        #expect(sent.isEmpty)                      // 11 days left: already told at 14
        (l, sent, _) = await look(l, at: drydockNow.addingTimeInterval(7 * 86400))
        #expect(sent.map(\.threshold) == [7])
        (l, sent, _) = await look(l, at: drydockNow.addingTimeInterval(20 * 86400))
        #expect(sent.map(\.threshold) == [1])      // already ended: the last one, once
        (_, sent, _) = await look(l, at: drydockNow.addingTimeInterval(21 * 86400))
        #expect(sent.isEmpty)
    }

    @Test func aRenewedOrGoneCertificateStaysQuiet() async {
        let (renewed, sent, _) = await look(ledger(days: 2), reread: .endsAt(drydockNow.addingTimeInterval(90 * 86400)))
        #expect(sent.isEmpty && renewed.clusters["c"]?.items.first?.notified == nil)
        let (gone, none, _) = await look(ledger(days: 2), reread: .gone)
        #expect(none.isEmpty && gone.clusters["c"]?.items.isEmpty == true)
        let (unread, quiet, _) = await look(ledger(days: 2), reread: .unreadable)
        #expect(quiet.isEmpty && unread.clusters["c"]?.items.first?.notified == nil)
        let (failed, _, _) = await look(ledger(days: 2), delivered: false)
        #expect(failed.clusters["c"]?.items.first?.notified == nil)
    }

    @Test func recordKeepsWhatCouldNotBeReadAndSavesNamesAndDatesOnly() async throws {
        var l = ledger(days: 3, notified: 7)
        let report = CertificateReport(clusterID: "c", entries: [], limitations: ["TLS Secrets not checked."], completeSources: [.webhookCA], generatedAt: drydockNow)
        l.record(report)
        #expect(l.clusters["c"]?.items.map(\.notified) == [7])
        l.record(CertificateReport(clusterID: "c", entries: [], limitations: [], completeSources: [.tlsSecret], generatedAt: drydockNow))
        #expect(l.clusters["c"]?.items.isEmpty == true)
        var never = CertificateLedger()
        never.record(CertificateReport(clusterID: "d", entries: [], limitations: ["x"], completeSources: [], generatedAt: drydockNow))
        #expect(never.clusters.isEmpty)
        let url = FileManager.default.temporaryDirectory.appending(path: "wh-ledger-\(UUID().uuidString)/dates.json")
        try ledger(days: 3).save(to: url)
        #expect(CertificateLedger.load(from: url) == ledger(days: 3))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

struct DrydockToolTests {
    private func box(_ client: DrydockFixtureClient) -> ClusterToolbox {
        let dev = testCluster("dev")
        let provider = DrydockToolboxProvider(
            upgrade: { cluster, target in await UpgradeCheckLoader.load(client: client, clusterID: cluster.id, target: target, cache: DecodedReleaseCache(), now: drydockNow) },
            certificates: { cluster in await CertificateLoader.load(client: client, clusterID: cluster.id, now: drydockNow) },
            volumes: { cluster in await VolumeUsageLoader.load(client: client, clusterID: cluster.id, now: drydockNow) },
            now: { drydockNow })
        return ClusterToolbox(source: FakeToolboxSource([dev]), policy: ToolboxPolicy(caller: .beacon(client: "c1"),
                              settings: StaticToolboxSettings(beacon: ["c1": BeaconScope(readClusters: ["dev"])])), extensions: [provider])
    }

    @Test func certificateOutputHasNoKeyMaterialAndKeepsItsNames() async {
        let client = DrydockFixtureClient { s in
            s.lists["secrets"] = [tlsSecret("api-token-tls", certificate(["secret.example.com"], days: 5))]
            s.lists["ingresses"] = []
        }
        let out = await box(client).call(.certificateExpiry, input: ["cluster": "dev"])
        #expect(!out.isError, "\(out.text)")
        #expect(out.text.contains("api-token-tls") && out.text.contains("secret.example.com") && out.text.contains("TLS Secret"))
        #expect(!out.text.contains("redacted"), "\(out.text)")
        #expect(!out.text.contains(privateKeyMarker) && !out.text.contains(Data(privateKeyMarker.utf8).base64EncodedString()) && !out.text.contains("BEGIN"))
        #expect(out.json["items"]?[0]?["days_left"]?.intValue == 5)
    }

    @Test func refusalsReadPlainlyAfterRedaction() async {
        let client = DrydockFixtureClient { s in
            s.errors = ["secrets": forbidden, "configmaps": forbidden]
            s.served = ["v1"]
        }
        let certificates = await box(client).call(.certificateExpiry, input: ["cluster": "dev"])
        #expect(certificates.text.contains("TLS Secrets not checked. Not permitted."), "\(certificates.text)")
        let upgrade = await box(client).call(.upgradeCheck, input: ["cluster": "dev", "target_version": "1.32"])
        #expect(upgrade.json["result"]?.stringValue != "Ready" && !upgrade.text.contains("redacted"), "\(upgrade.text)")
        #expect(upgrade.json["not_checked"]?.arrayValue?.isEmpty == false)
        #expect(await box(client).call(.upgradeCheck, input: ["cluster": "dev", "target_version": "soon"]).isError)
        let volumes = await box(client).call(.volumeUsage, input: ["cluster": "dev", "min_percent": 50])
        #expect(!volumes.isError)
    }
}

struct DrydockTelemetryTests {
    private func client(host: String, allowed: Bool = true) -> LiveKubeClient {
        LiveKubeClient(config: ClusterConfig(id: host, name: host, server: URL(string: "https://\(host)")!), secrets: ClusterSecrets(),
                       hostAllowed: { _ in allowed }, protocolClasses: [ScriptedAuthProtocol.self])
    }

    @Test func readsBothDocumentsThroughTheClient() async throws {
        ScriptedAuthProtocol.setBody(host: "telemetry.example.com", "# TYPE x gauge\napiserver_requested_deprecated_apis{group=\"\",resource=\"things\",version=\"v1\"} 1\n")
        let live = client(host: "telemetry.example.com")
        #expect(DeprecatedAPIRequest.parse(try await live.telemetry(.deprecatedAPIRequests)).requests.count == 1)
        #expect(!(try await live.telemetry(.nodeStatsSummary(node: "node-1.internal"))).isEmpty)
    }

    @Test func aStatusErrorAndABadNodeNameAndTheGateAreRefused() async {
        ScriptedAuthProtocol.script(host: "refused.example.com", statuses: [403])
        await #expect(throws: KubeError.self) { try await client(host: "refused.example.com").telemetry(.deprecatedAPIRequests) }
        for name in ["", "a/b", "..", "a..b", "A", "n?x=1", "n%2e", String(repeating: "a", count: 300)] {
            await #expect(throws: KubeError.self) { try await client(host: "names.example.com").telemetry(.nodeStatsSummary(node: name)) }
        }
        #expect(ScriptedAuthProtocol.authorizations(host: "names.example.com").isEmpty)
        await #expect(throws: KubeError.self) { try await client(host: "gated.example.com", allowed: false).telemetry(.deprecatedAPIRequests) }
        #expect(ScriptedAuthProtocol.authorizations(host: "gated.example.com").isEmpty)
    }
}
