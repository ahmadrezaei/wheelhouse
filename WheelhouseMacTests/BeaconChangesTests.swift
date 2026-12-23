import Foundation
import Testing
import WheelhouseDesktop
import WheelhouseKit
import WheelhouseUI
@testable import WheelhouseMac

/// The change requests an MCP client may send: what the sheet is given, and what the client is told.
@MainActor
@Suite("Beacon change requests")
struct BeaconChangesTests {
    private let cluster = ClusterConfig(id: "dev", name: "dev", server: URL(string: "https://dev.example.com")!, environment: .development)
    private let client = BeaconClientRef(id: "c1", label: "Claude Code")

    private func parse(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    // MARK: GitOps sync

    private func gitops(_ kind: String, _ plural: String, _ group: String, _ object: String) throws -> FixtureGitOpsClient {
        FixtureGitOpsClient(items: [plural: [try parse(object)]], groups: [(group, "v1", kind, plural)])
    }

    @Test func argoSyncNeverPrunesAndKeepsTheApplicationsOptions() async throws {
        let kube = try gitops("Application", "applications", "argoproj.io", #"""
        {"apiVersion":"argoproj.io/v1","kind":"Application","metadata":{"name":"checkout","namespace":"argocd"},
         "spec":{"source":{"repoURL":"https://git.example.com/d.git","targetRevision":"main"},"syncPolicy":{"syncOptions":["CreateNamespace=true"]}},
         "status":{"sync":{"status":"OutOfSync"},"health":{"status":"Healthy"}}}
        """#)
        let op = try await MacBeaconChanges.sync(controller: "argocd", kind: "application", name: "checkout", namespace: "argocd", kube: kube)
        #expect(kube.patches.isEmpty, "nothing is sent before the person confirms")
        _ = try await op.dryRun?()
        _ = try await op.apply()
        #expect(kube.patches.map(\.dryRun) == [true, false])
        let sync = kube.patches.last?.body.value(at: "operation.sync")
        #expect(sync?["prune"]?.boolValue == false)
        #expect(sync?["syncOptions"]?.arrayValue == ["CreateNamespace=true"])
    }

    @Test func aRunningSyncASuspendedObjectAndAMissingControllerAreRefused() async throws {
        let running = try gitops("Application", "applications", "argoproj.io", #"""
        {"apiVersion":"argoproj.io/v1","kind":"Application","metadata":{"name":"checkout","namespace":"argocd"},"spec":{"source":{"repoURL":"https://git.example.com/d.git"}},
         "status":{"operationState":{"phase":"Running"}}}
        """#)
        await #expect(throws: (any Error).self) { _ = try await MacBeaconChanges.sync(controller: "argocd", kind: "Application", name: "checkout", namespace: "argocd", kube: running) }
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await MacBeaconChanges.sync(controller: "flux", kind: "Kustomization", name: "x", namespace: "y", kube: running) }
        let suspended = try gitops("Kustomization", "kustomizations", "kustomize.toolkit.fluxcd.io", #"""
        {"apiVersion":"kustomize.toolkit.fluxcd.io/v1","kind":"Kustomization","metadata":{"name":"apps","namespace":"flux-system"},"spec":{"suspend":true,"sourceRef":{"kind":"GitRepository","name":"fleet"}}}
        """#)
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await MacBeaconChanges.sync(controller: "flux", kind: "Kustomization", name: "apps", namespace: "flux-system", kube: suspended) }
        #expect(running.patches.isEmpty && suspended.patches.isEmpty)
    }

    // MARK: Helm rollback

    private func record(_ revision: Int, status: String, replicas: Int) throws -> JSONValue {
        let release: JSONValue = ["name": "web", "namespace": "shop", "version": .int(revision), "info": ["status": .string(status)],
                                  "chart": ["metadata": ["name": "web", "version": .string("1.0.\(revision)")]],
                                  "manifest": .string("apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: \(replicas)\n")]
        let payload = try release.data().base64EncodedString()            // helm's own base64; gzip is optional
        return ["metadata": ["name": .string("sh.helm.release.v1.web.v\(revision)"), "namespace": "shop",
                             "labels": ["owner": "helm", "name": "web", "status": .string(status), "version": .string("\(revision)")]],
                "data": ["release": .string(Data(payload.utf8).base64EncodedString())]]
    }

    private func releases(_ records: [JSONValue]) -> FixtureGitOpsClient { FixtureGitOpsClient(items: ["secrets": records], groups: []) }

    private func runner() -> HelmRunner {
        let paths = AppPaths(gateActive: true, bundleID: nil, home: FileManager.default.temporaryDirectory.appending(path: "wh-beacon-\(UUID().uuidString)"))
        let cli = HelmCLI(executable: URL(fileURLWithPath: "/usr/bin/true"), version: HelmVersion(3, 14), environment: EnvironmentBuilder(snapshot: nil, paths: paths, home: paths.home))
        return HelmRunner(cli: cli, gangway: GangwayService(paths: paths, clusters: SnapshotClusterProvider { _ in throw UpstreamError.notReachable("unused") }))
    }

    private func rollback(_ kube: FixtureGitOpsClient, to revision: Int? = nil) async throws -> MacBeaconChanges.Operation {
        let made = runner()
        return try await MacBeaconChanges.rollback(release: "web", namespace: "shop", revision: revision, cluster: cluster, client: client, kube: kube, helm: { made })
    }

    @Test func rollbackResolvesThePreviousRevisionAndShowsWhatChanges() async throws {
        let op = try await rollback(releases([try record(1, status: "superseded", replicas: 1), try record(2, status: "superseded", replicas: 2),
                                              try record(3, status: "deployed", replicas: 5)]))
        #expect(op.summary == "Roll web in shop back to revision 2.")
        #expect(op.facts.contains { $0.label == "Revision" && $0.value == "3 → 2" })
        #expect(op.facts.contains { $0.label == "Changes" && $0.value.contains("Deployment") })
    }

    @Test func rollbackRefusesWhatCannotWork() async throws {
        let one = try record(1, status: "deployed", replicas: 1)
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await self.rollback(self.releases([one])) }               // nothing earlier
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await self.rollback(self.releases([one]), to: 1) }        // already there
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await self.rollback(self.releases([one]), to: 9) }        // not stored
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await self.rollback(self.releases([])) }                  // no release
        let pending = releases([one, try record(2, status: "pending-upgrade", replicas: 2)])
        await #expect(throws: MacBeaconChanges.NotPossible.self) { _ = try await self.rollback(pending) }
    }

    // MARK: Outcomes

    /// The 120 s limit passes while an approved write is still running: the client must hear how the write ended, not "timed out".
    @Test func aCancelledRequestStillWaitsForAWriteThatStarted() async throws {
        let result = MacBeaconChanges.Result()
        let op = MacBeaconChanges.Operation(apply: {
            try await Task.sleep(for: .milliseconds(300))
            return ["ok": true]
        })
        let sheet = MacBeaconChanges.confirmRequest(for: .restartRollout(kind: .deployment, name: "web", namespace: "shop"), operation: op, cluster: cluster, client: client,
                                                    recheck: { nil }, result: result)
        let write = Task { try await sheet.action() }
        while !result.isExecuting { await Task.yield() }
        let request = Task { () -> BeaconChangeOutcome? in
            await result.settled()
            return result.outcome
        }
        request.cancel()
        #expect(await request.value == .applied(["ok": true]))
        try await write.value
    }

    @Test func aRefusedRecheckAppliesNothing() async throws {
        let result = MacBeaconChanges.Result()
        var applied = false
        let op = MacBeaconChanges.Operation(apply: { applied = true; return [:] })
        let sheet = MacBeaconChanges.confirmRequest(for: .delete(kind: .pod, name: "web", namespace: "shop"), operation: op, cluster: cluster, client: client,
                                                    recheck: { "Beacon is off." }, result: result)
        await #expect(throws: MacBeaconChanges.BeaconRefused.self) { try await sheet.action() }
        #expect(!applied && result.outcome == .refused("Beacon is off."))
        #expect(sheet.origin == .beacon(client: "c1"))
    }

    /// The server answers a restart with the whole workload, plain-text environment variables included.
    @Test func scaleAndRestartReturnASummaryNotTheObject() async throws {
        let kube = DemoKubeClient(config: DemoFleet.configs[0])
        let page = try await kube.listRaw(.deployment, namespace: nil, options: ListOptions())
        let found = try #require(page["items"]?[0]?["metadata"])
        let name = try #require(found["name"]?.stringValue), namespace = found["namespace"]?.stringValue
        let restarted = try await MacBeaconChanges.execute(.restartRollout(kind: .deployment, name: name, namespace: namespace), on: kube, dryRun: false)
        #expect(restarted == ["restarted": .string("deployment/\(name)")])
        let scaled = try await MacBeaconChanges.execute(.scale(kind: .deployment, name: name, namespace: namespace, replicas: 2), on: kube, dryRun: false)
        #expect(scaled == ["scaled": .string("deployment/\(name)"), "replicas": 2])
    }

    @Test func rollbackIsOfferedOnlyWhereHelmCanRun() {
        let registry = ClusterRegistry(credentials: InMemoryCredentialStore(), metadata: InMemoryMetadataStore())
        let presenter = BeaconPresenter(registry: registry, activity: NoopActivityLog())
        #expect(!MacBeaconChanges(registry: registry, presenter: presenter).supports(.helmRollback))
        let made = runner()
        #expect(ChangeTool.allCases.allSatisfy(MacBeaconChanges(registry: registry, presenter: presenter, helm: { made }).supports))
    }
}
