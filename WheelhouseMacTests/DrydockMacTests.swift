import AppKit
import Observation
import SwiftUI
import Synchronization
import XCTest
@testable import WheelhouseKit
@testable import WheelhouseDesktop
@testable import WheelhouseMac

@MainActor
final class DrydockMacTests: XCTestCase {
    private func demoRegistry() -> ClusterRegistry {
        let registry = ClusterRegistry(credentials: InMemoryCredentialStore(), metadata: InMemoryMetadataStore(),
                                       defaults: UserDefaults(suiteName: "wh.drydock.\(UUID().uuidString)")!)
        registry.enterDemoMode(persist: false)
        return registry
    }

    private func temporaryFile() -> URL { FileManager.default.temporaryDirectory.appending(path: "wh-drydock-\(UUID().uuidString)/dates.json") }

    func testDemoClusterFillsEverySection() async throws {
        let registry = demoRegistry()
        let session = try XCTUnwrap(registry.clusters.first.flatMap { registry.session(for: $0.id) })
        let file = temporaryFile()
        let model = DrydockModel(session: session, watch: CertificateAlerts(file: file, deliver: { _ in false }))
        for section in DrydockSection.allCases {
            XCTAssertTrue(model.needsRun(section))
            await model.run(section)
            XCTAssertFalse(model.needsRun(section))
        }
        XCTAssertNotNil(model.upgrade)
        // Not every sample cluster has a certificate; one of them must.
        var certificates = 0
        for config in registry.clusters {
            let other = DrydockModel(session: try XCTUnwrap(registry.session(for: config.id)), watch: CertificateAlerts(file: file, deliver: { _ in false }))
            await other.run(.certificates)
            certificates += other.certificates?.entries.filter { $0.info != nil }.count ?? 0
        }
        XCTAssertGreaterThan(certificates, 0)
        XCTAssertTrue(model.volumes?.entries.contains { $0.sample != nil } ?? false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Demo dates are never saved")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for section in DrydockSection.allCases {
            window.contentView = NSHostingView(rootView: DrydockView(session: session, scope: DrydockScope(clusterID: session.config.id, section: section))
                .frame(width: 900, height: 600))
            window.layoutIfNeeded()
        }
        window.close()
    }

    func testUpgradeRowsHaveIdentitiesThatAreUniqueAcrossSections() async throws {
        let registry = demoRegistry()
        let session = try XCTUnwrap(registry.clusters.first.flatMap { registry.session(for: $0.id) })
        let model = DrydockModel(session: session, watch: CertificateAlerts(file: temporaryFile(), deliver: { _ in false }))
        await model.run(.upgrade)
        let report = try XCTUnwrap(model.upgrade)
        let sections = UpgradeFindingLevel.allCases.map { UpgradeCheckView.rows(report, level: $0) }
        XCTAssertGreaterThan(sections.filter { !$0.isEmpty }.count, 1, "Needs two sections to mean anything")
        let ids = sections.flatMap { $0 }.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(ids.count, report.findings.count)
    }

    func testACancelledRunLeavesNoResult() async throws {
        let registry = demoRegistry()
        let session = try XCTUnwrap(registry.clusters.first.flatMap { registry.session(for: $0.id) })
        let model = DrydockModel(session: session, watch: CertificateAlerts(file: temporaryFile(), deliver: { _ in false }))
        let task = Task { await model.run(.upgrade) }
        task.cancel()
        await task.value
        XCTAssertNil(model.upgrade)
        XCTAssertTrue(model.running.isEmpty)
    }

    func testDemoModeNeverNotifies() {
        var ledger = CertificateLedger()
        ledger.clusters["x"] = .init(checkedAt: Date(), items: [.init(source: .tlsSecret, namespace: "n", name: "c", notAfter: Date())])
        let file = temporaryFile()
        try? ledger.save(to: file)
        let alerts = CertificateAlerts(file: file, deliver: { _ in XCTFail("no notification in Demo"); return true })
        alerts.consider(registry: demoRegistry(), settings: AlertSettings(), on: true)
        XCTAssertNil(alerts.looking)
    }

    func testNotificationTextCanHideTheName() {
        let due = CertificateWatch.Due(cluster: "c", item: .init(source: .tlsSecret, namespace: "shop", name: "web-tls", notAfter: Date().addingTimeInterval(86400)), threshold: 1)
        let shown = CertificateAlerts.note(due, clusterName: "prod", hide: false, now: Date())
        XCTAssertTrue(shown.body.contains("shop/web-tls"))
        XCTAssertEqual(shown.id, "cert|c|tlsSecret|shop|web-tls|1")
        XCTAssertFalse(CertificateAlerts.note(due, clusterName: "prod", hide: true, now: Date()).body.contains("web-tls"))
    }

    /// A real (not Demo) registry whose clusters are never reached: nothing here reads through them.
    private func realRegistry(_ ids: [String]) throws -> ClusterRegistry {
        let registry = ClusterRegistry(credentials: InMemoryCredentialStore(), metadata: InMemoryMetadataStore(),
                                       defaults: UserDefaults(suiteName: "wh.drydock.\(UUID().uuidString)")!)
        for id in ids {
            try registry.add(ClusterConfig(id: id, name: id, server: URL(string: "https://\(id).invalid")!), secrets: ClusterSecrets())
        }
        return registry
    }

    private func due(_ clusters: [ClusterID], at date: Date) -> CertificateLedger {
        var ledger = CertificateLedger()
        for id in clusters {
            ledger.clusters[id] = .init(checkedAt: date, items: [.init(source: .tlsSecret, namespace: "n", name: "c", notAfter: date.addingTimeInterval(86400))])
        }
        return ledger
    }

    func testQuietHoursAndOptedOutClustersAreLeftAlone() async throws {
        let registry = try realRegistry(["wh-a", "wh-b"])
        let now = Date()
        let file = temporaryFile()
        try due(["wh-a", "wh-b"], at: now).save(to: file)
        let alerts = CertificateAlerts(file: file, deliver: { _ in XCTFail("quiet"); return true }, authorized: { true })

        var quiet = AlertSettings()
        quiet.quietHoursEnabled = true
        let minute = Calendar.current.component(.hour, from: now) * 60 + Calendar.current.component(.minute, from: now)
        quiet.quietStartMinutes = (minute + 1440 - 60) % 1440
        quiet.quietEndMinutes = (minute + 60) % 1440
        alerts.consider(registry: registry, settings: quiet, on: true, now: now)
        XCTAssertNil(alerts.looking)

        var optedOut = AlertSettings()
        optedOut.disabledClusters = ["wh-a", "wh-b"]
        alerts.consider(registry: registry, settings: optedOut, on: true, now: now)
        await alerts.looking?.value
        XCTAssertEqual(alerts.ledger.clusters.values.flatMap(\.items).compactMap(\.notified), [])
    }

    func testNothingIsReadWithoutPermissionToNotify() async throws {
        let registry = try realRegistry(["wh-a"])
        let file = temporaryFile()
        try due(["wh-a"], at: Date()).save(to: file)
        let alerts = CertificateAlerts(file: file, deliver: { _ in XCTFail("not allowed"); return true }, authorized: { false })
        alerts.consider(registry: registry, settings: AlertSettings(), on: true)
        await alerts.looking?.value
        XCTAssertNil(alerts.ledger.lastLooked)
    }

    func testAUserCheckDuringALookKeepsTheNotifiedMark() throws {
        let now = Date()
        let file = temporaryFile()
        let before = due(["wh-a"], at: now)
        var newer = before
        newer.clusters["wh-a"]?.checkedAt = now.addingTimeInterval(5)
        try newer.save(to: file)
        var after = before
        after.lastLooked = now
        after.clusters["wh-a"]?.items[0].notified = 1
        let alerts = CertificateAlerts(file: file, deliver: { _ in true }, authorized: { true })
        alerts.merge(after, from: before, known: ["wh-a"])
        XCTAssertEqual(alerts.ledger.clusters["wh-a"]?.items.first?.notified, 1)
        XCTAssertEqual(alerts.ledger.clusters["wh-a"]?.checkedAt, now.addingTimeInterval(5))
        // In Demo mode the known clusters are not the person's: nothing is pruned.
        alerts.merge(after, from: before, known: nil)
        XCTAssertNotNil(alerts.ledger.clusters["wh-a"])
    }

    func testARemovedClusterLeavesTheDiskAtOnce() throws {
        let file = temporaryFile()
        try due(["wh-a", "wh-b"], at: Date()).save(to: file)
        let alerts = CertificateAlerts(file: file, deliver: { _ in true }, authorized: { true })
        ClusterEvents.postInvalidated("wh-a", removed: true)
        let gone = expectation(description: "pruned")
        DispatchQueue.main.async { gone.fulfill() }
        wait(for: [gone], timeout: 2)
        XCTAssertEqual(alerts.ledger.clusters.keys.sorted(), ["wh-b"])
    }

    func testARebuiltSessionChangesTheViewIdentity() throws {
        let registry = try realRegistry(["wh-a"])
        let scope = DrydockScope(clusterID: "wh-a", section: .upgrade)
        let first = DrydockRootView.identity(registry: registry, scope: scope)
        var config = try XCTUnwrap(registry.config(for: "wh-a"))
        config.server = URL(string: "https://elsewhere.invalid")!
        try registry.update(config)
        XCTAssertNotEqual(first, DrydockRootView.identity(registry: registry, scope: scope))
    }

    func testAKeptTargetIsDroppedAfterTheUpgradeAndAnotherTargetHidesTheResult() async throws {
        let registry = demoRegistry()
        let session = try XCTUnwrap(registry.clusters.first.flatMap { registry.session(for: $0.id) })
        let model = DrydockModel(session: session, watch: CertificateAlerts(file: temporaryFile(), deliver: { _ in false }))
        model.target = MinorVersion(1, 2)
        await model.run(.upgrade)
        XCTAssertNil(model.target)
        let report = try XCTUnwrap(model.upgrade)
        XCTAssertNotEqual(report.verdict, .targetNotNewer)
        XCTAssertFalse(UpgradeCheckView.isStale(report, target: nil))
        XCTAssertFalse(UpgradeCheckView.isStale(report, target: report.target))
        XCTAssertTrue(UpgradeCheckView.isStale(report, target: report.target.next))
    }

    /// The view's `.task(id:)` cancels its run when the target changes and starts another: the new result must survive that.
    func testDroppingAKeptTargetSurvivesTheTaskRestart() async throws {
        let registry = demoRegistry()
        let session = try XCTUnwrap(registry.clusters.first.flatMap { registry.session(for: $0.id) })
        let model = DrydockModel(session: session, watch: CertificateAlerts(file: temporaryFile(), deliver: { _ in false }))
        await model.run(.upgrade)
        let first = try XCTUnwrap(model.upgrade)
        model.target = MinorVersion(1, 2)      // chosen before the cluster was upgraded
        var refresh: Task<Void, Never>?
        withObservationTracking { _ = model.target } onChange: { MainActor.assumeIsolated { refresh?.cancel() } }
        refresh = Task { await model.run(.upgrade) }
        await refresh?.value
        XCTAssertNil(model.target)
        if model.needsRun(.upgrade) { await model.run(.upgrade) }
        let after = try XCTUnwrap(model.upgrade)
        XCTAssertGreaterThan(after.generatedAt, first.generatedAt)
        XCTAssertEqual(after.target, first.target)
    }

    func testARemovedClustersModelIsDropped() throws {
        let registry = try realRegistry(["wh-a"])
        let hub = DrydockHub()
        weak var model: DrydockModel?
        try autoreleasepool {
            model = hub.model(for: try XCTUnwrap(registry.session(for: "wh-a")))
        }
        XCTAssertNotNil(model)
        ClusterEvents.postInvalidated("wh-a", removed: true)
        let delivered = expectation(description: "delivered")
        DispatchQueue.main.async { delivered.fulfill() }
        wait(for: [delivered], timeout: 2)
        XCTAssertNil(model)
    }
}
