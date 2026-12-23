import Foundation

/// Newer chart versions for installed releases, from the repository indexes that are already on disk.
///
/// A release does not record the repository it came from, so a chart name alone proves nothing. A candidate counts only when
/// something else agrees (the home page, a source, a maintainer, or the installed version being in that repository); anything
/// less is reported as "possibly", never as fact.
public enum ChartUpdates {
    /// What a release says about its own chart.
    public struct Installed: Sendable, Hashable {
        public var chart: String
        public var version: String
        public var home: String?
        public var sources: [String]
        public var maintainers: [String]

        public init(chart: String, version: String, home: String? = nil, sources: [String] = [], maintainers: [String] = []) {
            self.chart = chart
            self.version = version
            self.home = home
            self.sources = sources
            self.maintainers = maintainers
        }

        public init(_ metadata: HelmRelease.ChartMetadata) {
            self.init(chart: metadata.name, version: metadata.version, home: metadata.home, sources: metadata.sources,
                      maintainers: metadata.maintainers.map(\.name))
        }
    }

    public enum Bump: String, Sendable, Hashable { case major, minor, patch, prerelease }

    public struct Candidate: Sendable, Hashable {
        public var repository: String
        public var version: String
        public var appVersion: String?
        public var deprecated: Bool
        public var bump: Bump
        public var reference: String
    }

    /// Nothing newer in the corroborated repositories.
    public struct Current: Sendable, Hashable {
        /// `repository/chart`, only when exactly one repository is corroborated.
        public var reference: String?
        public var deprecated: Bool
    }

    public enum Result: Sendable, Hashable {
        /// Exactly one repository is corroborated and it has something newer.
        case available(Candidate)
        /// Newer versions exist, but which repository the release came from is not certain.
        case possible(Candidate, others: [String])
        /// A corroborated repository has nothing newer.
        case current(Current)
        /// No repository lists this chart, the version cannot be read, or nothing is newer and nothing is corroborated.
        case unknown

        public var candidate: Candidate? {
            switch self {
            case .available(let c), .possible(let c, _): c
            case .current, .unknown: nil
            }
        }

        /// The chart a plain Upgrade may start with; nil when choosing one would be a guess.
        public var preferredReference: String? {
            switch self {
            case .available(let c): c.reference
            case .current(let current): current.reference
            case .possible, .unknown: nil
            }
        }

        public var isDeprecated: Bool {
            if case .current(let current) = self { return current.deprecated }
            return candidate?.deprecated ?? false
        }

        /// The text of the Update column; nil when there is nothing to say.
        public func text(installed: String) -> String? {
            switch self {
            case .available(let c): "\(installed) → \(c.version)"
            case .possible(let c, _): "Possibly \(c.version) in \(c.repository)"
            case .current, .unknown: nil
            }
        }
    }

    public static func check(_ installed: Installed, indexes: [String: HelmRepositoryIndex]) -> Result {
        guard let have = SemanticVersion(installed.version) else { return .unknown }
        var newer: [(candidate: Candidate, version: SemanticVersion, corroborated: Bool)] = []
        var corroboratedRepositories: [String] = []
        var deprecated = false
        for repository in indexes.keys.sorted() {
            guard let chart = indexes[repository]?.charts.first(where: { $0.name == installed.chart }) else { continue }
            let corroborated = corroborates(chart, installed: installed, have: have)
            if corroborated {
                corroboratedRepositories.append(repository)
                deprecated = deprecated || chart.latest.deprecated
            }
            let newest = chart.versions.compactMap { v in SemanticVersion(v.version).map { (v, $0) } }
                .filter { $0.1 > have && (have.isPrerelease || !$0.1.isPrerelease) }
                .max { $0.1 < $1.1 }
            guard let (version, parsed) = newest else { continue }
            let candidate = Candidate(repository: repository, version: version.version, appVersion: version.appVersion,
                                      deprecated: version.deprecated || chart.latest.deprecated, bump: bump(from: have, to: parsed),
                                      reference: "\(repository)/\(chart.name)")
            newer.append((candidate, parsed, corroborated))
        }
        // Corroborated repositories speak first; uncorroborated ones only when nothing is corroborated at all.
        let pool = corroboratedRepositories.isEmpty ? newer : newer.filter(\.corroborated)
        guard let best = pool.max(by: { ($0.candidate.deprecated ? 0 : 1, $0.version) < ($1.candidate.deprecated ? 0 : 1, $1.version) }) else {
            if corroboratedRepositories.isEmpty { return .unknown }
            let only = corroboratedRepositories.count == 1 ? "\(corroboratedRepositories[0])/\(installed.chart)" : nil
            return .current(Current(reference: only, deprecated: deprecated))
        }
        if corroboratedRepositories.count == 1 { return .available(best.candidate) }
        return .possible(best.candidate, others: pool.map(\.candidate.repository).filter { $0 != best.candidate.repository })
    }

    /// The check for many releases at once, off the caller's actor.
    @concurrent
    public static func check(all installed: [String: Installed], indexes: [String: HelmRepositoryIndex]) async -> [String: Result] {
        installed.mapValues { check($0, indexes: indexes) }
    }

    static func bump(from a: SemanticVersion, to b: SemanticVersion) -> Bump {
        if a.major != b.major { return .major }
        if a.minor != b.minor { return .minor }
        if a.patch != b.patch { return .patch }
        return .prerelease
    }

    private static func corroborates(_ chart: HelmChartSummary, installed: Installed, have: SemanticVersion) -> Bool {
        if chart.versions.contains(where: { $0.version == installed.version }) { return true }
        if let a = normalised(installed.home), a == normalised(chart.home) { return true }
        let sources = Set((chart.sources ?? []).compactMap(normalised))
        if installed.sources.compactMap(normalised).contains(where: sources.contains) { return true }
        let maintainers = Set(chart.maintainers.map { $0.lowercased() })
        return installed.maintainers.contains { !$0.isEmpty && maintainers.contains($0.lowercased()) }
    }

    private static func normalised(_ url: String?) -> String? {
        guard var s = url?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return nil }
        for scheme in ["https://", "http://"] where s.hasPrefix(scheme) { s.removeFirst(scheme.count) }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix(".git") { s.removeLast(4) }
        return s.isEmpty ? nil : s
    }

    /// The age in whole days of the oldest index, when it is more than a week old.
    public static func staleIndexDays(lastUpdated: [String: Date], now: Date) -> Int? {
        guard let oldest = lastUpdated.values.min() else { return nil }
        let age = now.timeIntervalSince(oldest)
        return age > 7 * 86_400 ? Int(age / 86_400) : nil
    }
}
