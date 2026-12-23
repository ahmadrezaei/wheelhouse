import AppKit
import Foundation
import SwiftUI
import Testing
import WheelhouseKit
@testable import WheelhouseMac

@Suite("Logbook pane")
@MainActor
struct LogbookPaneTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func entry(_ id: String, hoursAgo: Double, kind: LogbookKind = .configEdit, namespace: String? = "apps",
                       object: ResourceKind = .configMap) -> LogbookEntry {
        LogbookEntry(id: id, time: now.addingTimeInterval(-hoursAgo * 3_600), kind: kind, object: LogbookObject(object, namespace: namespace, name: id),
                     title: id, source: "test")
    }

    @Test func rowsGetOneHeaderPerDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let rows = LogbookRow.rows([entry("a", hoursAgo: 0), entry("b", hoursAgo: 0.1), entry("c", hoursAgo: 24)], now: now, calendar: calendar)
        let headers = rows.compactMap { if case .day(let title) = $0 { title } else { nil } }
        #expect(headers == ["Today", "Yesterday"])
        #expect(rows.count == 5)
    }

    @Test func theTableFillsItsWidthAndGroupsByDay() throws {
        var warning = entry("a", hoursAgo: 0)
        warning.severity = .warning
        warning.detail = "detail"
        warning.cause = "Possible cause: b, just before."
        let rows = LogbookRow.rows([warning, entry("b", hoursAgo: 0)], now: now)
        let host = NSHostingView(rootView: LogbookTable(rows: rows) { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first }
        let table = try #require(find(host))
        #expect(table.numberOfRows == 3)
        #expect(table.tableColumns[0].width > 700)
        let cell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true))
        cell.layoutSubtreeIfNeeded()
        #expect(cell.frame.height > 50)
        #expect(!cell.hasAmbiguousLayout)
    }

    @Test func entryPointsAreForWorkloadsAndScopeTheObject() {
        let ref = ResourceRef(clusterID: "c", kind: .deployment, namespace: "apps", name: "web")
        #expect(LogbookEntryPoints.supports(.deployment) && LogbookEntryPoints.supports(.cronJob))
        #expect(!LogbookEntryPoints.supports(.secret) && !LogbookEntryPoints.supports(.pod))
        #expect(LogbookEntryPoints.destination(for: ref) == .logbook(LogbookScope(clusterID: "c", namespace: "apps", object: ref)))
        #expect(LogbookEntryPoints.rowActions(for: ref, pusher: nil).isEmpty)
    }

    @Test func problemsWithOneMessageShareALine() {
        let lines = LogbookModel.problemLines([LogbookProblem(source: "Pods", message: "No."), LogbookProblem(source: "Nodes", message: "No.")])
        #expect(lines == ["Not shown or incomplete: Pods, Nodes. No."])
    }

    @Test func aLoadHappensOncePerKeyAndKeepsProblems() async {
        let lists = Counter()
        let reads = LogbookReads(
            discovery: { DiscoveryInfo(resources: []) },
            listRaw: { kind, _, _ in
                await lists.add()
                if kind == .node { throw KubeError.forbidden(verb: "list", resource: "nodes", namespace: nil, message: "no") }
                return ["items": []]
            },
            listEdits: { _, _, _, _ in EditRecordPage(items: []) },
            listMetadata: { kind, _, _, _ in ObjectMetadataList(kind: kind, items: [], resourceVersion: nil, continueToken: nil) })
        let model = LogbookModel(now: { [now] in now })
        let change = ActivityEntry(time: now, cluster: "c", verb: "Scale", object: "deployment/web", result: "ok", namespace: "apps")
        await model.load(.init(namespace: nil, refresh: 0), cluster: "c", reads: reads) { [change] }
        let first = await lists.value
        await model.load(.init(namespace: nil, refresh: 0), cluster: "c", reads: reads) { [change] }
        #expect(await lists.value == first)
        await model.render(model.filters(namespaces: [], focus: nil))
        #expect(model.page.entries.map(\.title) == ["Scale deployment/web"])
        #expect(model.rows.count == 2)
        await model.render(model.filters(namespaces: ["other", "third"], focus: nil))
        #expect(model.page.total == 0)
        #expect(model.problems.map(\.source) == ["Nodes"])
        model.kinds = [.helm]
        await model.render(model.filters(namespaces: [], focus: nil))
        #expect(model.page.total == 0)
        await model.load(.init(namespace: nil, refresh: 1), cluster: "c", reads: reads) { [change] }
        #expect(await lists.value > first)
    }

    private func slowReads(_ delay: Duration) -> LogbookReads {
        LogbookReads(discovery: { DiscoveryInfo(resources: []) },
                     listRaw: { _, _, _ in try await Task.sleep(for: delay); return ["items": []] },
                     listEdits: { _, _, _, _ in EditRecordPage(items: []) },
                     listMetadata: { kind, _, _, _ in ObjectMetadataList(kind: kind, items: [], resourceVersion: nil, continueToken: nil) })
    }

    /// The task of a namespace change: the old load is cancelled while the new one already runs.
    @Test func anOlderLoadNeverEndsTheNewerOnesSpinner() async {
        let model = LogbookModel(now: { [now] in now })
        let slow = slowReads(.seconds(30))
        await model.load(.init(namespace: "a", refresh: 0), cluster: "overlap", reads: slowReads(.zero)) { [] }
        #expect(model.loadedAt != nil)
        let older = Task { await model.load(.init(namespace: "b", refresh: 0), cluster: "overlap", reads: slow) { [] } }
        try? await Task.sleep(for: .milliseconds(50))
        // Nothing of namespace "a" counts as loaded for "b".
        #expect(model.loadedAt == nil && model.isLoading)
        let newer = Task { await model.load(.init(namespace: "c", refresh: 0), cluster: "overlap", reads: slow) { [] } }
        try? await Task.sleep(for: .milliseconds(50))
        older.cancel()
        await older.value
        #expect(model.isLoading)
        newer.cancel()
        await newer.value
        #expect(!model.isLoading)
        // Going back to "a" reads again: its entries were dropped.
        await model.load(.init(namespace: "a", refresh: 0), cluster: "overlap", reads: slowReads(.zero)) { [] }
        #expect(model.loadedAt != nil)
    }

    @Test func theActivityWindowShowsTheNamespace() {
        let entry = ActivityEntry(verb: "Scale", object: "deployment/web", result: "ok", namespace: "staging")
        #expect(ActivityView.objectText(entry) == "staging/deployment/web")
        let gangway = ActivityEntry(verb: "patch", object: "staging/deployments/web", result: "forwarded", namespace: "staging")
        #expect(ActivityView.objectText(gangway) == "staging/deployments/web")
        #expect(ActivityView.objectText(ActivityEntry(verb: "Cordon", object: "node/n", result: "ok")) == "node/n")
    }

    @Test func theMenuKeepsItsEntryWhenTheListChanges() throws {
        var opened: [String] = []
        let coordinator = LogbookTable(rows: [.entry(entry("old", hoursAgo: 0))]) { opened.append($0.id) }.makeCoordinator()
        let item = NSMenuItem(title: "Open", action: nil, keyEquivalent: "")
        item.representedObject = entry("old", hoursAgo: 0)
        coordinator.parent = LogbookTable(rows: [.entry(entry("new", hoursAgo: 0))]) { opened.append($0.id) }
        coordinator.openItem(item)
        #expect(opened == ["old"])
    }
}

private actor Counter {
    var value = 0
    func add() { value += 1 }
}
