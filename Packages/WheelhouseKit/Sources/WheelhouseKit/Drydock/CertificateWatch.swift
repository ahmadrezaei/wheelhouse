import Foundation

/// The names and end dates of the last certificate check of each cluster, kept so a notification can be planned without reading
/// anything. Nothing else of a certificate is saved.
public struct CertificateLedger: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        public var source: CertificateSource
        public var namespace: String
        public var name: String
        public var notAfter: Date
        /// The smallest threshold (days) already notified, so each is told once.
        public var notified: Int?

        public init(source: CertificateSource, namespace: String, name: String, notAfter: Date, notified: Int? = nil) {
            self.source = source
            self.namespace = namespace
            self.name = name
            self.notAfter = notAfter
            self.notified = notified
        }
        var key: String { "\(source.rawValue)|\(namespace)|\(name)" }
    }

    public struct Cluster: Codable, Sendable, Equatable {
        public var checkedAt: Date
        public var items: [Item]
    }

    public var clusters: [ClusterID: Cluster] = [:]
    public var lastLooked: Date?
    public init() {}

    public static let itemCap = 3000

    /// Replaces what a check read completely; what it could not read keeps the dates it had.
    public mutating func record(_ report: CertificateReport) {
        let old = clusters[report.clusterID]?.items ?? []
        let previous = Dictionary(old.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var items: [String: Item] = [:]
        for item in old where !report.completeSources.contains(item.source) { items[item.key] = item }
        for entry in report.entries {
            guard entry.source != .missingSecret, let ends = entry.endsAt else { continue }
            var item = Item(source: entry.source, namespace: entry.namespace, name: entry.name, notAfter: ends)
            if let before = previous[item.key], before.notAfter == ends { item.notified = before.notified }
            items[item.key] = item
        }
        // A check that read nothing at all is not a check of this cluster.
        guard !report.completeSources.isEmpty || !items.isEmpty else { return }
        let sorted = items.values.sorted { ($0.notAfter, $0.key) < ($1.notAfter, $1.key) }
        clusters[report.clusterID] = Cluster(checkedAt: report.generatedAt, items: Array(sorted.prefix(Self.itemCap)))
    }

    /// The soonest-ending certificates across clusters that end within `days`.
    public func soonest(within days: Int = 30, limit: Int, now: Date, clusters wanted: Set<ClusterID>) -> [(cluster: ClusterID, item: Item)] {
        let until = now.addingTimeInterval(Double(days) * 86400)
        // Leftovers that ended long ago would hold these places for good.
        let since = now.addingTimeInterval(-30 * 86400)
        return clusters.filter { wanted.contains($0.key) }
            .flatMap { id, cluster in cluster.items.filter { $0.notAfter <= until && $0.notAfter >= since }.map { (cluster: id, item: $0) } }
            .sorted { ($0.item.notAfter, $0.cluster, $0.item.key) < ($1.item.notAfter, $1.cluster, $1.item.key) }
            .prefix(limit).map { $0 }
    }

    public static func load(from url: URL) -> CertificateLedger {
        guard let data = try? Data(contentsOf: url), let ledger = try? JSONDecoder().decode(CertificateLedger.self, from: data) else { return CertificateLedger() }
        return ledger
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// When to notify about a certificate: at 14, 7 and 1 days before it ends, once each, and only after reading it again.
public enum CertificateWatch {
    public static let thresholds = [1, 7, 14]
    public static let interval: TimeInterval = 24 * 3600
    /// Certificates read again in one look; the rest wait for the next day. Failed reads are not counted.
    public static let rereadCap = 10
    /// Unreadable certificates after which the rest of a cluster waits.
    public static let failureCap = 3
    /// When the next look is, after one that could not read anything.
    public static let retryInterval: TimeInterval = 3600

    public struct Due: Sendable, Equatable {
        public var cluster: ClusterID
        public var item: CertificateLedger.Item
        public var threshold: Int
    }

    static func threshold(notAfter: Date, now: Date) -> Int? {
        let left = notAfter.timeIntervalSince(now)
        return thresholds.first { left <= Double($0) * 86400 }
    }

    static func isDue(_ item: CertificateLedger.Item, now: Date) -> Int? {
        guard let threshold = threshold(notAfter: item.notAfter, now: now) else { return nil }
        if let notified = item.notified, notified <= threshold { return nil }
        return threshold
    }

    /// Looks at the saved dates, at most once a day. `reread` reads one certificate; `deliver` posts and returns false when it could not.
    public static func look(_ ledger: CertificateLedger, clusters wanted: Set<ClusterID>, now: Date,
                            reread: @Sendable (ClusterID, CertificateLedger.Item) async -> CertificateLoader.Reread,
                            deliver: @Sendable (Due) async -> Bool) async -> CertificateLedger {
        if let last = ledger.lastLooked, now.timeIntervalSince(last) < interval, last <= now { return ledger }
        var out = ledger
        out.lastLooked = now
        let due = ledger.clusters.filter { wanted.contains($0.key) }
            .flatMap { id, cluster in cluster.items.filter { isDue($0, now: now) != nil }.map { (id, $0) } }
            .sorted { ($0.1.notAfter, $0.0, $0.1.key) < ($1.1.notAfter, $1.0, $1.1.key) }
        var read = 0
        // A cluster that cannot be read at all is left at once; single unreadable certificates only after a few, so neither
        // other clusters nor the cluster's other certificates are held back.
        var failures: [ClusterID: Int] = [:]
        for (cluster, saved) in due {
            if Task.isCancelled || read >= rereadCap { break }
            if failures[cluster, default: 0] >= failureCap { continue }
            guard let index = out.clusters[cluster]?.items.firstIndex(where: { $0.key == saved.key }) else { continue }
            let answer = await reread(cluster, saved)
            if answer == .unavailable { failures[cluster] = failureCap; continue }
            if answer == .unreadable { failures[cluster, default: 0] += 1; continue }
            read += 1
            switch answer {
            case .gone:
                out.clusters[cluster]?.items.remove(at: index)
            case .unreadable, .unavailable:
                continue
            case .endsAt(let date):
                var item = saved
                if date != item.notAfter { item.notAfter = date; item.notified = nil }
                if let threshold = isDue(item, now: now), await deliver(Due(cluster: cluster, item: item, threshold: threshold)) { item.notified = threshold }
                out.clusters[cluster]?.items[index] = item
            }
        }
        if read == 0, !failures.isEmpty { out.lastLooked = now.addingTimeInterval(retryInterval - interval) }
        return out
    }
}
