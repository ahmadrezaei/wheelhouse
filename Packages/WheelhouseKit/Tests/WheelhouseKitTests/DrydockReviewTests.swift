import Foundation
import Synchronization
import Testing
@testable import WheelhouseKit

/// Sends a status line and some bytes, then nothing: the server that never finishes. Also records query strings.
final class TrickleProtocol: URLProtocol, @unchecked Sendable {
    static let queries = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: url.host == "trickle-error.example.com" ? 403 : 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.host == "query.example.com" {
            Self.queries.withLock { $0.append(url.query ?? "") }
            client?.urlProtocol(self, didLoad: Data(#"{"metadata":{},"items":[]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let line = "# TYPE x gauge\napiserver_requested_deprecated_apis{group=\"\",resource=\"things\",version=\"v1\"} 1\n"
        client?.urlProtocol(self, didLoad: Data((line + String(repeating: "# padding\n", count: 2000)).utf8))
    }
    override func stopLoading() {}
}

private func liveClient(_ host: String) -> LiveKubeClient {
    LiveKubeClient(config: ClusterConfig(id: host, name: host, server: URL(string: "https://\(host)")!), secrets: ClusterSecrets(),
                   hostAllowed: { _ in true }, protocolClasses: [TrickleProtocol.self])
}

private func upgradeReport(_ client: DrydockFixtureClient, target: MinorVersion? = nil) async -> UpgradeReport {
    await UpgradeCheckLoader.load(client: client, clusterID: "c", target: target, cache: DecodedReleaseCache(), now: drydockNow)
}

private func node(_ version: String) -> JSONValue { object("n1", "", ["status": ["nodeInfo": ["kubeletVersion": .string(version)]]]) }

private func toolbox(_ client: DrydockFixtureClient) -> ClusterToolbox {
    let provider = DrydockToolboxProvider(
        upgrade: { cluster, target in await UpgradeCheckLoader.load(client: client, clusterID: cluster.id, target: target, cache: DecodedReleaseCache(), now: drydockNow) },
        certificates: { cluster in await CertificateLoader.load(client: client, clusterID: cluster.id, now: drydockNow) },
        volumes: { cluster in await VolumeUsageLoader.load(client: client, clusterID: cluster.id, now: drydockNow) },
        now: { drydockNow })
    return ClusterToolbox(source: FakeToolboxSource([testCluster("dev")]), policy: ToolboxPolicy(caller: .beacon(client: "c1"),
                          settings: StaticToolboxSettings(beacon: ["c1": BeaconScope(readClusters: ["dev"])])), extensions: [provider])
}

struct DrydockReviewTests {
    @Test(arguments: ["q\u{301}", "a\u{200D}b", "a\u{301}", "1\u{20E3}"])
    func namesThatOnlyLookLikeLettersAreRefused(_ name: String) async {
        #expect(!ProxyTarget.isDNSLabel(name) && !ProxyTarget.isPort(name))
        #expect(throws: KubeError.self) { try ProxyTarget.validate(namespace: "shop", service: name, port: "80") }
        #expect(throws: KubeError.self) { try ProxyTarget.validate(namespace: name, service: "web", port: "80") }
        #expect(throws: KubeError.self) { try ProxyTarget.validate(namespace: "shop", service: "web", port: name) }
        await #expect(throws: KubeError.self) { try await liveClient("names2.example.com").telemetry(.nodeStatsSummary(node: name)) }
        #expect(ProxyTarget.isDNSLabel("web-1") && ProxyTarget.isPort("8080") && ProxyTarget.isPort("http"))
    }

    @Test func aStrangeServerVersionBuildsNoBackwardsRange() {
        #expect(UpgradeReport.targets(current: MinorVersion(0, 50)) == [MinorVersion(0, 51)])
        #expect(UpgradeReport.targets(current: MinorVersion(2, 0)) == [MinorVersion(2, 1)])
        #expect(UpgradeReport.targets(current: MinorVersion(1, 999)) == [MinorVersion(1, 1000)])
    }

    @Test func aTargetThatIsNotNewerIsNeverReady() async {
        let client = DrydockFixtureClient { s in s.served = ["v1"]; s.lists["nodes"] = [node("v1.31.0")] }
        for target in [MinorVersion(1, 31), MinorVersion(1, 20)] {
            let report = await upgradeReport(client, target: target)
            #expect(report.verdict == .targetNotNewer && report.findings.isEmpty)
        }
        #expect(client.requests.allSatisfy { $0 == "version" })
        let out = await toolbox(client).call(.upgradeCheck, input: ["cluster": "dev", "target_version": "1.31"])
        #expect(out.isError && !out.text.contains("Ready"), "\(out.text)")
    }

    @Test func aTargetPastTheTableListsWhatIsAnnouncedAndIsNotReady() async {
        let last = KubeDeprecations.knownThrough
        let client = DrydockFixtureClient { s in s.version = "v\(last).0"; s.served = ["v1"]; s.lists["nodes"] = [node("v\(last).0")] }
        let report = await upgradeReport(client)
        #expect(report.target == last.next && !report.isFinal && report.verdict == .notFinal, "\(report.gaps)")
        #expect(report.announced.contains { $0.apiVersion == "resource.k8s.io/v1beta2" } && report.announced.allSatisfy { $0.removedIn == last.next })
        let text = report.markdown(clusterName: "c")
        #expect(text.contains("not final") && text.contains("Announced removals") && !text.contains("Ready"))
        let out = await toolbox(client).call(.upgradeCheck, input: ["cluster": "dev"])
        #expect(out.json["removal_list_final"]?.boolValue == false && out.json["announced_removals"]?.arrayValue?.isEmpty == false)
        // The last version the table knows: final.
        let final = await upgradeReport(DrydockFixtureClient { s in
            s.version = "v1.\(last.minor - 1).0"; s.served = ["v1"]; s.lists["nodes"] = [node("v\(last).0")]
        })
        #expect(final.target == last && final.isFinal && final.verdict == .ready && final.announced.isEmpty)
    }

    @Test func removalBoundariesOfAGeneratedRow() async throws {
        let served = { (version: String, target: MinorVersion) async -> Bool in
            let client = DrydockFixtureClient { s in s.version = version; s.served = ["v1", "resource.k8s.io/v1beta1"] }
            return await upgradeReport(client, target: target).findings.contains { $0.check == .servedAPIs }
        }
        #expect(await served("v1.36.0", MinorVersion(1, 38)))
        #expect(!(await served("v1.36.0", MinorVersion(1, 37))))
        #expect(!(await served("v1.38.0", MinorVersion(1, 39))))
    }

    @Test func aServerThatNeverFinishesIsCutOffAtTheDeadline() async throws {
        let start = ContinuousClock.now
        let metrics = try await liveClient("trickle.example.com")
            .telemetry(.deprecatedAPIRequests, metricsDeadline: .milliseconds(400), nodeStatsDeadline: .milliseconds(400))
        let parsed = DeprecatedAPIRequest.parse(metrics)
        #expect(parsed.truncated && parsed.requests.count == 1)
        await #expect(throws: KubeError.self) {
            try await liveClient("trickle.example.com")
                .telemetry(.nodeStatsSummary(node: "n1"), metricsDeadline: .milliseconds(400), nodeStatsDeadline: .milliseconds(400))
        }
        #expect(ContinuousClock.now - start < .seconds(8))
    }

    @Test func aContinueTokenIsSentOnce() async throws {
        var options = ListOptions()
        options.continueToken = "abc"
        _ = try await liveClient("query.example.com").list(Pod.self, kind: .pod, namespace: nil, options: options)
        let query = try #require(TrickleProtocol.queries.withLock { $0.last })
        #expect(query.components(separatedBy: "continue=abc").count == 2, "\(query)")
    }

    @Test func aRepeatedTokenIsTruncationAndAMissingItemsFieldIsAnError() async throws {
        let client = DrydockFixtureClient { s in s.answers["nodes"] = ["metadata": ["continue": "same"], "items": [["metadata": ["name": "n"]]]] }
        let page = try await DrydockReading.pages(.node, client: client, cap: 5000)
        #expect(page.truncated && client.requests.count == 2)
        let empty = DrydockFixtureClient { s in s.answers["nodes"] = ["metadata": [:]] }
        await #expect(throws: KubeError.self) { try await DrydockReading.pages(.node, client: empty, cap: 5000) }
    }

    @Test func emptyHelmSecretsWithRefusedConfigMapsIsNotDone() async {
        let client = DrydockFixtureClient { s in s.errors["configmaps"] = forbidden }
        let state = await upgradeReport(client).checks[.helmReleases]
        #expect(state != .done && state?.reason?.contains("ConfigMaps") == true)
    }

    @Test func theMetricScopeIsAlwaysStated() async {
        let client = DrydockFixtureClient()
        let report = await upgradeReport(client)
        #expect(!report.findings.contains { $0.check == .liveRequests })
        #expect(report.markdown(clusterName: "c").contains(UpgradeReport.liveRequestsScope))
        let out = await toolbox(client).call(.upgradeCheck, input: ["cluster": "dev"])
        #expect(out.json["note"]?.stringValue?.contains("one API server") == true)
    }

    @Test func unreadableSamplesMakeTheCheckPartial() async {
        let client = DrydockFixtureClient { s in
            s.metrics = Data("apiserver_requested_deprecated_apis{version=\"v1\",resource=\"things\"} oops\napiserver_requested_deprecated_apis{version=\"v1\",resource=\"x\"} 0\n".utf8)
        }
        let state = await upgradeReport(client).checks[.liveRequests]
        #expect(state == .partial("1 sample could not be read."))
    }

    @Test func oldKubeletsMayBeOnlyTwoMinorsBehind() async {
        let blocked = { (kubelet: String, target: MinorVersion) async -> Bool in
            let client = DrydockFixtureClient { s in s.version = "v1.\(target.minor - 1).0"; s.lists["nodes"] = [node(kubelet)] }
            return await upgradeReport(client, target: target).findings.contains { $0.check == .kubeletSkew }
        }
        #expect(await blocked("v1.24.0", MinorVersion(1, 27)))
        #expect(!(await blocked("v1.24.0", MinorVersion(1, 26))))
        #expect(!(await blocked("v1.25.0", MinorVersion(1, 28))))
        #expect(await blocked("v1.25.0", MinorVersion(1, 29)))
    }

    @Test func aDamagedBlockIsAnErrorNotTheNextCertificate() {
        let leaf = certificate(["a.example.com"], days: 5).replacingOccurrences(of: "\n-----END", with: "!!\n-----END")
        let chain = leaf + certificate([], days: 900, subject: "intermediate")
        #expect(throws: CertificateParseError.self) { try CertificateParser.certificates(pem: chain) }
        let cut = certificate(["a.example.com"], days: 5) + "-----BEGIN CERTIFICATE-----\nMIIB\n"
        #expect(throws: CertificateParseError.self) { try CertificateParser.certificates(pem: cut) }
    }

    @Test func hostsAreUnknownWhenNamesWereCut() async throws {
        let names = (0..<210).map { "h\($0).example.com" }
        let client = DrydockFixtureClient { s in
            s.lists["secrets"] = [tlsSecret("many", certificate(names, days: 100))]
            s.lists["ingresses"] = [object("web", "shop", ["spec": ["tls": [["secretName": "many", "hosts": ["h1.example.com", "h205.example.com"]]]]])]
        }
        let entry = try #require(await CertificateLoader.load(client: client, clusterID: "c", now: drydockNow).entries.first { $0.name == "many" })
        #expect(entry.info?.namesCut == true && entry.uncoveredHosts.isEmpty && entry.unknownHosts == ["h205.example.com"])
        let out = await toolbox(client).call(.certificateExpiry, input: ["cluster": "dev", "within_days": 1])
        #expect(out.text.contains("hosts_coverage_unknown") && !out.text.contains("hosts_not_covered"), "\(out.text)")
    }

    @Test func aSecretOfAnotherTypeIsNotMissing() async {
        // The TLS list is filtered by type on a server; the fixture returns both and the loader skips the Opaque one.
        let client = DrydockFixtureClient { s in
            s.answers["secrets"] = ["metadata": [:], "items": []]
            s.lists["secrets"] = [object("opaque", "shop", ["type": "Opaque"])]
            s.lists["ingresses"] = [object("web", "shop", ["spec": ["tls": [["secretName": "opaque"], ["secretName": "nowhere"]]]])]
        }
        let entries = await CertificateLoader.load(client: client, clusterID: "c", now: drydockNow).entries
        #expect(entries.first { $0.name == "opaque" }?.source == .tlsSecret)
        #expect(entries.first { $0.name == "opaque" }?.problem?.contains("not of type") == true)
        #expect(entries.first { $0.name == "nowhere" }?.source == .missingSecret)
    }

    @Test func aDriverWithoutNumbersIsNotCalledUnmountedAndASharedDiskIsNamed() async {
        let claim = { (name: String) in object(name, "shop", ["spec": ["resources": ["requests": ["storage": "1Gi"]]]]) }
        let pod = { (name: String) in
            object(name, "shop", ["spec": ["nodeName": "n1", "volumes": [["name": "d", "persistentVolumeClaim": ["claimName": .string(name)]]]], "status": ["phase": "Running"]])
        }
        let client = DrydockFixtureClient { s in
            s.lists["persistentvolumeclaims"] = [claim("hostpath"), claim("local")]
            s.lists["pods"] = [pod("hostpath"), pod("local")]
            s.stats["n1"] = Data(#"{"pods":[{"volume":[{"pvcRef":{"name":"local","namespace":"shop"},"usedBytes":11677519872,"capacityBytes":117514047488}]}]}"#.utf8)
        }
        let report = await VolumeUsageLoader.load(client: client, clusterID: "c", now: drydockNow)
        #expect(report.entries.first { $0.claim == "hostpath" }?.note == "Mounted, but its storage driver doesn't report usage.")
        #expect(report.entries.first { $0.claim == "local" }?.isSharedDisk == true)
        let out = await toolbox(client).call(.volumeUsage, input: ["cluster": "dev"])
        let item = out.json["items"]?.arrayValue?.first { $0["claim"]?.stringValue == "local" }
        #expect(item?["disk_percent"]?.intValue == 9 && item?["percent"] == nil && item?["used_bytes"] == nil, "\(out.text)")
    }

    private func ledger(_ clusters: [ClusterID: Int], days: Double = 2) -> CertificateLedger {
        var l = CertificateLedger()
        for (id, count) in clusters {
            l.clusters[id] = .init(checkedAt: drydockNow, items: (0..<count).map {
                .init(source: .tlsSecret, namespace: "n", name: "c\($0)", notAfter: drydockNow.addingTimeInterval(days * 86400 + Double($0)))
            })
        }
        return l
    }

    @Test func anUnreadableClusterDoesNotStarveTheOthers() async {
        var l = ledger(["broken": 15])
        l.clusters["good"] = ledger(["good": 3], days: 5).clusters["good"]
        let reads = Mutex<[ClusterID]>([]), sent = Mutex<[ClusterID]>([])
        _ = await CertificateWatch.look(l, clusters: ["broken", "good"], now: drydockNow, reread: { cluster, item in
            reads.withLock { $0.append(cluster) }
            return cluster == "broken" ? .unavailable : .endsAt(item.notAfter)
        }, deliver: { due in sent.withLock { $0.append(due.cluster) }; return true })
        #expect(reads.withLock { $0.filter { $0 == "broken" }.count } == 1)
        #expect(sent.withLock { $0 } == ["good", "good", "good"])
    }

    @Test func oneUnreadableCertificateDoesNotHoldItsClusterBack() async {
        let sent = Mutex<[String]>([]), reads = Mutex(0)
        let answer = { @Sendable (bad: Set<String>, item: CertificateLedger.Item) -> CertificateLoader.Reread in
            reads.withLock { $0 += 1 }
            return bad.contains(item.name) ? .unreadable : .endsAt(item.notAfter)
        }
        _ = await CertificateWatch.look(ledger(["c": 3]), clusters: ["c"], now: drydockNow, reread: { _, item in answer(["c0"], item) },
                                        deliver: { due in sent.withLock { $0.append(due.item.name) }; return true })
        #expect(sent.withLock { $0 } == ["c1", "c2"])
        reads.withLock { $0 = 0 }
        _ = await CertificateWatch.look(ledger(["c": 8]), clusters: ["c"], now: drydockNow, reread: { _, item in answer(Set((0..<8).map { "c\($0)" }), item) },
                                        deliver: { _ in true })
        #expect(reads.withLock { $0 } == CertificateWatch.failureCap)
    }

    @Test func rereadTellsAnUnavailableClusterFromAnUnreadableObject() async {
        for (error, expected) in [(KubeError.unauthorized(message: nil), CertificateLoader.Reread.unavailable), (.unreachable(cause: "x"), .unavailable),
                                  (forbidden, .unreadable), (.decoding("x"), .unreadable)] {
            let client = DrydockFixtureClient { s in s.errors["secrets"] = error }
            #expect(await CertificateLoader.reread(client: client, source: .tlsSecret, namespace: "n", name: "c") == expected)
        }
    }

    @Test func aMarkerTheDecoderSkipsIsAnErrorAndAByteOrderMarkIsNot() throws {
        let leaf = certificate(["a.example.com"], days: 5), ca = certificate([], days: 900, subject: "intermediate")
        #expect(try CertificateParser.certificates(pem: "\u{FEFF}" + leaf + "\u{FEFF}" + ca).map(\.subject) == ["leaf", "intermediate"])
        let damaged = [leaf.replacingOccurrences(of: "-----BEGIN", with: "-----BEGN"),
                       leaf.replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "-----BEGIN CERTIFICATE----"),
                       leaf.replacingOccurrences(of: " CERTIFICATE-----", with: " TRUSTED CERTIFICATE-----")]
        for first in damaged {
            #expect(throws: CertificateParseError.self) { try CertificateParser.certificates(pem: first + ca) }
        }
    }

    @Test func anErrorBodyThatNeverEndsIsCutOffAndKeepsItsStatus() async {
        let start = ContinuousClock.now
        do {
            _ = try await liveClient("trickle-error.example.com")
                .telemetry(.deprecatedAPIRequests, metricsDeadline: .milliseconds(400), nodeStatsDeadline: .milliseconds(400))
            Issue.record("no error")
        } catch KubeError.forbidden {
        } catch { Issue.record("\(error)") }
        #expect(ContinuousClock.now - start < .seconds(8))
    }

    @Test func aLookThatReadNothingIsRetriedAfterAnHour() async {
        let out = await CertificateWatch.look(ledger(["c": 1]), clusters: ["c"], now: drydockNow, reread: { _, _ in .unreadable }, deliver: { _ in true })
        let reads = Mutex(0)
        for (later, expected) in [(1800.0, 0), (3700.0, 1)] {
            _ = await CertificateWatch.look(out, clusters: ["c"], now: drydockNow.addingTimeInterval(later), reread: { _, _ in
                reads.withLock { $0 += 1 }
                return .unreadable
            }, deliver: { _ in true })
            #expect(reads.withLock { $0 } == expected)
        }
    }

    @Test func longEndedLeftoversLeaveTheSoonestList() {
        var l = ledger(["c": 1], days: -400)
        l.clusters["d"] = ledger(["d": 1], days: -3).clusters["d"]
        #expect(l.soonest(limit: 3, now: drydockNow, clusters: ["c", "d"]).map(\.cluster) == ["d"])
    }
}
