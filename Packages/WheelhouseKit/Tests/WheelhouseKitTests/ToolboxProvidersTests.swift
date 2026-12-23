import Foundation
import Synchronization
import Testing
@testable import WheelhouseKit

/// The Helm, GitOps and Survey tools as Beacon offers them: through the toolbox, so policy, redaction and the size limit apply.
@Suite("Toolbox providers")
struct ToolboxProvidersTests {
    private let dev = testCluster("dev")

    private func toolbox(_ providers: [any ToolboxExtensionProviding], clusters: [ClusterConfig]? = nil, reads: Set<ClusterID> = ["dev"],
                         access: @escaping @Sendable (ClusterConfig) -> ReadOnlyKubeAccess = FakeToolboxSource.standardAccess) -> ClusterToolbox {
        ClusterToolbox(source: FakeToolboxSource(clusters ?? [dev], access: access),
                       policy: ToolboxPolicy(caller: .beacon(client: "c1"), settings: StaticToolboxSettings(beacon: ["c1": BeaconScope(readClusters: reads)])),
                       extensions: providers)
    }

    // MARK: Helm

    private func helm(_ metas: [(name: String, namespace: String, revision: Int, status: String)], forbidden: Bool = false) throws -> (ClusterToolbox, String) {
        let secret = try HelmFixtures.object("helm3-secret-v2")
        let (client, host) = FakeAPI.client { req in
            if req.path.hasSuffix("/secrets") || req.path.hasSuffix("/configmaps") {
                if forbidden { return .forbidden(resource: "secrets", namespace: nil) }
                return .json(req.path.hasSuffix("/secrets") ? helmMetadataPage(metas) : helmMetadataPage([]))
            }
            return req.path.hasSuffix("/sh.helm.release.v1.wh-fixture.v2") ? .json(secret) : .notFound()
        }
        return (toolbox([HelmToolboxProvider(cache: DecodedReleaseCache())]) { _ in ReadOnlyKubeAccess(client) }, host)
    }

    @Test func helmListReadsMetadataOnlyAndPutsProblemsFirst() async throws {
        let (box, host) = try helm([("api", "shop", 1, "deployed"), ("wh-fixture", "wh-m6a", 1, "superseded"), ("wh-fixture", "wh-m6a", 2, "failed")])
        let out = await box.call(.helmListReleases, input: ["cluster": "dev"])
        #expect(!out.isError, "\(out.text)")
        #expect(out.json["total"]?.intValue == 2)
        #expect(out.json["items"]?[0]?["name"]?.stringValue == "wh-fixture")
        #expect(out.json["items"]?[0]?["status"]?.stringValue == "failed" && out.json["items"]?[0]?["revision"]?.intValue == 2)
        #expect(FakeAPI.requests(host: host).allSatisfy { $0.accept?.contains("PartialObjectMetadata") == true }, "no release payload is read for a list")
    }

    @Test func helmGetMasksValuesAndReturnsNoManifest() async throws {
        let (box, _) = try helm([("wh-fixture", "wh-m6a", 1, "superseded"), ("wh-fixture", "wh-m6a", 2, "deployed")])
        let out = await box.call(.helmGetRelease, input: ["cluster": "dev", "release": "wh-fixture", "namespace": "wh-m6a"])
        #expect(!out.isError, "\(out.text)")
        #expect(out.json.value(at: "chart.version")?.stringValue == "0.2.0")
        #expect(out.json.value(at: "values.replicas")?.intValue == 2)
        #expect(!out.text.contains("fixture-token-2") && !out.text.contains("fixture-password-2"))
        #expect(out.json["objects"]?.arrayValue?.contains("ConfigMap/-/wh-fixture-config") == true)
        #expect(!out.text.contains("registry.k8s.io/pause"), "the manifest text stays in the app")
        #expect(out.json["history"]?.arrayValue?.compactMap { $0["revision"]?.intValue } == [2, 1])
    }

    @Test func helmGetSaysWhatIsMissing() async throws {
        let (box, _) = try helm([("wh-fixture", "wh-m6a", 2, "deployed")])
        let revision = await box.call(.helmGetRelease, input: ["cluster": "dev", "release": "wh-fixture", "revision": 9])
        #expect(revision.json["error"]?.stringValue == "revision_not_found")
        let (empty, _) = try helm([])
        #expect(await empty.call(.helmGetRelease, input: ["cluster": "dev", "release": "nope"]).json["error"]?.stringValue == "release_not_found")
        let (twice, _) = try helm([("wh-fixture", "a", 1, "deployed"), ("wh-fixture", "b", 1, "deployed")])
        #expect(await twice.call(.helmGetRelease, input: ["cluster": "dev", "release": "wh-fixture"]).json["error"]?.stringValue == "ambiguous_release")
        let (locked, _) = try helm([], forbidden: true)
        #expect(await locked.call(.helmListReleases, input: ["cluster": "dev"]).json["error"]?.stringValue == "forbidden")
    }

    // MARK: GitOps

    private static let discovery: DiscoveryInfo = {
        let kinds = [("kustomize.toolkit.fluxcd.io", "v1", "Kustomization", "kustomizations"), ("argoproj.io", "v1alpha1", "Application", "applications")]
        return DiscoveryInfo(resources: kinds.map {
            let v: JSONValue = ["name": .string($0.3), "namespaced": true, "kind": .string($0.2), "verbs": ["list", "get"], "group": .string($0.0), "version": .string($0.1)]
            return try! v.decode(APIResource.self)
        })
    }()
    private static let healthy: JSONValue = [
        "metadata": ["name": "apps", "namespace": "flux-system"], "spec": ["path": "./apps", "sourceRef": ["kind": "GitRepository", "name": "fleet"]],
        "status": ["conditions": [["type": "Ready", "status": "True"]], "lastAppliedRevision": "main@sha1:3f2a9c1d0e", "lastAttemptedRevision": "main@sha1:3f2a9c1d0e"]]
    private static let drifted: JSONValue = [
        "metadata": ["name": "checkout", "namespace": "argocd"],
        "spec": ["project": "shop", "source": ["repoURL": "https://bot:hunter2@git.example.com/deploy.git", "path": "checkout", "targetRevision": "main"]],
        "status": ["sync": ["status": "OutOfSync"], "health": ["status": "Degraded"]]]

    private static func gitopsAccess(refusingArgo: Bool = false) -> @Sendable (ClusterConfig) -> ReadOnlyKubeAccess {
        { _ in
            ReadOnlyKubeAccess(discovery: { discovery }, listRaw: { kind, _, _ in
                if kind.plural == "applications" {
                    if refusingArgo { throw KubeError.forbidden(verb: "list", resource: "applications", namespace: nil, message: "no") }
                    return ["items": [drifted]]
                }
                return ["items": [healthy]]
            })
        }
    }

    @Test func gitopsListsBothControllersProblemsFirstWithoutCredentials() async {
        let out = await toolbox([GitOpsToolboxProvider()], access: Self.gitopsAccess()).call(.gitopsStatus, input: ["cluster": "dev"])
        #expect(out.json["flux"]?.boolValue == true && out.json["argocd"]?.boolValue == true)
        #expect(out.json["total"]?.intValue == 2 && out.json["problems"]?.intValue == 1)
        #expect(out.json["items"]?[0]?["name"]?.stringValue == "checkout" && out.json["items"]?[0]?["controller"]?.stringValue == "argocd")
        #expect(!out.text.contains("hunter2"))
        let few = await toolbox([GitOpsToolboxProvider()], access: Self.gitopsAccess()).call(.gitopsStatus, input: ["cluster": "dev", "problems_only": true])
        #expect(few.json["items"]?.arrayValue?.count == 1)
    }

    @Test func sourcesLoseTheirCredentialsOnly() {
        #expect(GitOpsToolboxProvider.withoutUserInfo("bot:hunter2@git.example.com/deploy.git") == "git.example.com/deploy.git")
        #expect(GitOpsToolboxProvider.withoutUserInfo("https://bot:p@ss@git.example.com/d") == "https://git.example.com/d")
        for kept in ["git@github.com:acme/deploy.git", "github.com/acme/deploy@main", "GitRepository/fleet"] { #expect(GitOpsToolboxProvider.withoutUserInfo(kept) == kept) }
    }

    @Test func gitopsSaysWhichKindsItCouldNotReadAndWhenNothingIsInstalled() async {
        let partial = await toolbox([GitOpsToolboxProvider()], access: Self.gitopsAccess(refusingArgo: true)).call(.gitopsStatus, input: ["cluster": "dev"])
        #expect(partial.json["items"]?.arrayValue?.count == 1)
        #expect(partial.json["not_readable"]?[0]?["kind"]?.stringValue == "Application")
        let none = await toolbox([GitOpsToolboxProvider()]).call(.gitopsStatus, input: ["cluster": "dev"])
        #expect(!none.isError && none.json["total"]?.intValue == 0)
    }

    // MARK: Survey

    private static func finding(_ rule: String, _ severity: Severity, _ namespace: String) -> SecurityFinding {
        SecurityFinding(ruleID: rule, severity: severity, clusterID: "dev", namespace: namespace, object: FindingObject(kind: "Deployment", namespace: namespace, name: "web"),
                        title: "Finding \(rule)", evidence: ["privileged: true"])
    }
    private static func report(_ findings: [SecurityFinding]) -> SurveyReport {
        SurveyReport(clusterID: "dev", findings: findings, psa: [], limitations: [], generatedAt: Date(), bindingCount: 0, workloadCount: 1, durationMs: 1)
    }

    @Test func surveyFiltersCountsAcceptedRisksAndScansOnce() async {
        let scans = LockedValue(0)
        let findings = [Self.finding("WH-W01", .critical, "shop"), Self.finding("WH-W02", .medium, "shop"), Self.finding("WH-W03", .low, "other")]
        var accepted = AcceptedRiskBook()
        accepted.accept(findings[1], scope: .finding, reason: "known", days: 30)
        let book = accepted
        let box = toolbox([SurveyToolboxProvider(risks: { book }, report: { _ in
            scans.withLock { $0 += 1 }
            return Self.report(findings)
        })])
        let all = await box.call(.surveyFindings, input: ["cluster": "dev"])
        #expect(all.json["total"]?.intValue == 2 && all.json["accepted"]?.intValue == 1)
        #expect(all.json["items"]?[0]?["severity"]?.stringValue == "critical")
        let high = await box.call(.surveyFindings, input: ["cluster": "dev", "severity": "high"])
        #expect(high.json["items"]?.arrayValue?.compactMap { $0["rule"]?.stringValue } == ["WH-W01"])
        let one = await box.call(.surveyFindings, input: ["cluster": "dev", "limit": 1])
        #expect(one.json["omitted"]?.intValue == 1)
        #expect(await box.call(.surveyFindings, input: ["cluster": "dev", "namespace": "other"]).json["total"]?.intValue == 1)
        #expect(await box.call(.surveyFindings, input: ["cluster": "dev", "severity": "bad"]).isError)
        #expect(scans.withLock { $0 } == 1)
    }

    @Test func aFailedSurveyIsNotRemembered() async {
        let scans = LockedValue(0)
        let box = toolbox([SurveyToolboxProvider { _ in scans.withLock { $0 += 1; return $0 } == 1 ? nil : Self.report([]) }])
        #expect(await box.call(.surveyFindings, input: ["cluster": "dev"]).json["error"]?.stringValue == "survey_unavailable")
        #expect(await box.call(.surveyFindings, input: ["cluster": "dev"]).json["total"]?.intValue == 0)
    }

    // MARK: Beacon

    /// Every tool Beacon lists has an implementation, and none describes itself as unfinished.
    @Test func beaconOffersNoStub() async {
        let providers: [any ToolboxExtensionProviding] = [HelmToolboxProvider(), GitOpsToolboxProvider(), SurveyToolboxProvider { _ in nil }, SchemaToolboxProvider { _ in nil },
                                                           LogbookToolboxProvider(),
                                                           DrydockToolboxProvider(upgrade: { _, _ in nil }, certificates: { _ in nil }, volumes: { _ in nil })]
        let supplied = providers.reduce(into: Set<ReadTool>()) { $0.formUnion($1.tools) }
        for tool in ReadTool.allCases where tool.family != nil { #expect(supplied.contains(tool), "\(tool.rawValue)") }
        for tool in ToolCatalog.definitions(for: .beacon(client: "c1")) { #expect(!tool.description.contains("Not available"), "\(tool.name)") }
    }

    @Test func aClusterOutsideTheScopeNeverReachesAProvider() async {
        let scans = LockedValue(0)
        let box = toolbox([SurveyToolboxProvider { _ in scans.withLock { $0 += 1 }; return Self.report([]) }], clusters: [dev, testCluster("prod", env: .production)])
        #expect(await box.call(.surveyFindings, input: ["cluster": "prod"]).json["error"]?.stringValue == "cluster_not_found")
        #expect(scans.withLock { $0 } == 0)
    }

    @Test func beaconPassesItsProvidersToTheToolbox() async {
        let handler = BeaconToolHandler(client: BeaconClientRef(id: "c1", label: "x"), source: FakeToolboxSource([dev]),
                                        settings: StaticToolboxSettings(beacon: ["c1": BeaconScope(readClusters: ["dev"])]), gate: { .ok },
                                        extensions: [SurveyToolboxProvider { _ in Self.report([]) }])
        let result = await handler.callTool(name: "survey_findings", arguments: ["cluster": "dev"], context: MCPCallContext())
        #expect(!result.isError && result.structured?.value(at: "data.total")?.intValue == 0)
    }
}
