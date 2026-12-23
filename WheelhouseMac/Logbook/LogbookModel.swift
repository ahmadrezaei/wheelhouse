import Foundation
import Observation
import WheelhouseKit

enum LogbookRange: String, CaseIterable, Identifiable, Sendable {
    case hour = "1 h", threeHours = "3 h", day = "24 h", week = "7 d"
    var id: String { rawValue }
    var seconds: TimeInterval {
        switch self {
        case .hour: 3_600
        case .threeHours: 3 * 3_600
        case .day: 24 * 3_600
        case .week: 7 * 24 * 3_600
        }
    }
}

/// What one Logbook pane holds. It reads when the pane opens and on Refresh; it starts no watch of its own. The events of the
/// shared event store are merged in while the pane is visible. Merging and filtering run off the main actor, and the result is
/// kept, so that a redraw costs nothing.
@MainActor @Observable
final class LogbookModel {
    /// What a load depends on. A change means the data on screen is for something else.
    struct Key: Hashable { var namespace: String?; var refresh: Int }

    /// What the shown list depends on. A change means ``render(_:)`` has to run.
    struct Filters: Hashable {
        var version = 0
        var namespaces: [String] = []
        var focus: LogbookTimeline.Focus?
        var range = LogbookRange.threeHours
        var kinds = Set(LogbookKind.allCases)
        var search = ""
    }

    private(set) var page = LogbookTimeline.Page()
    private(set) var rows: [LogbookRow] = []
    private(set) var problems: [LogbookProblem] = []
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    /// Bumped whenever what was read, or the events, changed.
    private(set) var version = 0
    /// The filters ``page`` was made for.
    private(set) var rendered: Filters?

    var range = LogbookRange.threeHours
    var kinds = Set(LogbookKind.allCases)
    var search = ""
    var refreshCount = 0

    @ObservationIgnored private var snapshot: LogbookSnapshot?
    @ObservationIgnored private var activity: [ActivityEntry] = []
    @ObservationIgnored private var liveEvents: [KubeEvent] = []
    @ObservationIgnored private var cluster: ClusterID = ""
    @ObservationIgnored private var loadedKey: Key?
    @ObservationIgnored private var shownNamespace: String?
    /// The newest load; an older one that ends later changes nothing.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var assembled: (version: Int, entries: [LogbookEntry])?
    @ObservationIgnored private var pendingRebuild: Task<Void, Never>?
    @ObservationIgnored private var now: @MainActor () -> Date

    init(now: @escaping @MainActor () -> Date = { Date() }) { self.now = now }

    func filters(namespaces: [String], focus: LogbookTimeline.Focus?) -> Filters {
        Filters(version: version, namespaces: namespaces, focus: focus, range: range, kinds: kinds, search: search)
    }

    /// Reads every source once. Coming back to a pane that already holds this key reads nothing.
    func load(_ key: Key, cluster: ClusterID, reads: LogbookReads, activity fetch: @MainActor () async -> [ActivityEntry]) async {
        generation += 1
        let mine = generation
        guard key != loadedKey else {
            isLoading = false
            return
        }
        self.cluster = cluster
        if shownNamespace != key.namespace {
            shownNamespace = key.namespace
            (snapshot, loadedKey, loadedAt, assembled) = (nil, nil, nil, nil)
            (page, rows, rendered, problems, liveEvents) = (LogbookTimeline.Page(), [], nil, [], [])
            version += 1
        }
        isLoading = true
        do {
            let loaded = try await LogbookLoader.load(reads, cluster: cluster, namespace: key.namespace, includeEvents: false)
            let records = await fetch()
            try Task.checkCancellation()
            guard mine == generation else { return }
            snapshot = loaded
            activity = records
            problems = loaded.problems
            loadedKey = key
            loadedAt = now()
            isLoading = false
            version += 1
        } catch {
            // Cancelled: the next appearance loads again. A newer load keeps its own spinner.
            if mine == generation { isLoading = false }
        }
    }

    /// Events change often: the list is rebuilt at most once a second.
    func update(events: [KubeEvent]) {
        liveEvents = events
        guard pendingRebuild == nil, snapshot != nil else { return }
        pendingRebuild = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.pendingRebuild = nil
            self?.version += 1
        }
    }

    /// Makes ``page`` and ``rows`` for `filters`. Run it in a task keyed by `filters`: a newer key cancels this one.
    func render(_ filters: Filters) async {
        guard let snapshot else { return }
        let entries: [LogbookEntry]
        if let assembled, assembled.version == filters.version {
            entries = assembled.entries
        } else {
            entries = await Self.assemble(snapshot, events: liveEvents, activity: activity, cluster: cluster)
            guard !Task.isCancelled else { return }
            assembled = (filters.version, entries)
        }
        let time = now()
        let made = await Self.filter(entries, filters, now: time)
        guard !Task.isCancelled else { return }
        (page, rows, rendered) = (made.page, made.rows, filters)
    }

    @concurrent private nonisolated static func assemble(_ snapshot: LogbookSnapshot, events: [KubeEvent], activity: [ActivityEntry],
                                                         cluster: ClusterID) async -> [LogbookEntry] {
        snapshot.timeline(events: events, activity: activity, cluster: cluster)
    }

    @concurrent private nonisolated static func filter(_ entries: [LogbookEntry], _ filters: Filters,
                                                       now: Date) async -> (page: LogbookTimeline.Page, rows: [LogbookRow]) {
        let query = LogbookTimeline.Query(since: now.addingTimeInterval(-filters.range.seconds), kinds: filters.kinds, text: filters.search,
                                          focus: filters.focus, namespaces: Set(filters.namespaces))
        let page = LogbookTimeline.page(entries, query: query)
        return (page, LogbookRow.rows(page.entries, now: now))
    }

    /// Problems with the same message on one line.
    static func problemLines(_ problems: [LogbookProblem]) -> [String] {
        var order: [String] = []
        var sources: [String: [String]] = [:]
        for p in problems {
            if sources[p.message] == nil { order.append(p.message) }
            sources[p.message, default: []].append(p.source)
        }
        return order.map { "Not shown or incomplete: \(sources[$0]!.joined(separator: ", ")). \($0)" }
    }
}

/// The table's rows: day headers and entries.
enum LogbookRow: Hashable {
    case day(String)
    case entry(LogbookEntry)

    static func rows(_ entries: [LogbookEntry], now: Date, calendar: Calendar = .current) -> [LogbookRow] {
        var out: [LogbookRow] = []
        var current: Date?
        for entry in entries {
            let day = calendar.startOfDay(for: entry.time)
            if day != current {
                current = day
                out.append(.day(title(of: day, now: now, calendar: calendar)))
            }
            out.append(.entry(entry))
        }
        return out
    }

    static func title(of day: Date, now: Date, calendar: Calendar) -> String {
        let today = calendar.startOfDay(for: now)
        if day == today { return "Today" }
        if day == calendar.date(byAdding: .day, value: -1, to: today) { return "Yesterday" }
        var style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        style.timeZone = calendar.timeZone
        return day.formatted(style)
    }
}
