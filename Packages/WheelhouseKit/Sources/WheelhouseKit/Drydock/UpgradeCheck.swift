import Foundation

/// The checks of the upgrade report, in the order they run.
public enum UpgradeCheckID: String, CaseIterable, Sendable, Hashable {
    case servedAPIs, helmReleases, liveRequests, lastApplied, kubeletSkew, disruption, webhooks

    public var title: String {
        switch self {
        case .servedAPIs: "Served API versions"
        case .helmReleases: "Helm releases"
        case .liveRequests: "Clients calling removed APIs"
        case .lastApplied: "Applied manifests"
        case .kubeletSkew: "Node versions"
        case .disruption: "Drain readiness"
        case .webhooks: "Admission webhooks"
        }
    }
}

public enum UpgradeFindingLevel: Int, Comparable, Sendable, CaseIterable {
    case blocks, fixFirst, information

    public var title: String {
        switch self {
        case .blocks: "Blocks the upgrade"
        case .fixFirst: "Fix first"
        case .information: "For information"
        }
    }
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct UpgradeFinding: Sendable, Hashable, Identifiable {
    public var level: UpgradeFindingLevel
    public var check: UpgradeCheckID
    /// What the problem is, in one line.
    public var title: String
    /// The object concerned: `Deployment shop/api`.
    public var object: String
    public var replacement: String?
    public var action: String

    public init(level: UpgradeFindingLevel, check: UpgradeCheckID, title: String, object: String, replacement: String? = nil, action: String) {
        self.level = level
        self.check = check
        self.title = title
        self.object = object
        self.replacement = replacement
        self.action = action
    }

    public var id: String { "\(check.rawValue)|\(object)|\(title)" }
}

public enum UpgradeCheckState: Sendable, Hashable {
    case done
    /// Part of the check ran: what it found is shown, but "nothing found" means nothing.
    case partial(String)
    case notChecked(String)

    public var reason: String? {
        switch self {
        case .done: nil
        case .partial(let r), .notChecked(let r): r
        }
    }
}

public enum UpgradeVerdict: Sendable, Equatable {
    case blocked, fixFirst, ready
    /// Some checks did not run fully.
    case incomplete(Int)
    /// Nothing found, but the target is newer than the deprecation table, so the removals are not all announced yet.
    case notFinal
    /// The target is not newer than the cluster: there is no upgrade to check.
    case targetNotNewer
    /// The cluster's version could not be read.
    case versionUnknown

    public var title: String {
        switch self {
        case .blocked: "Blocked"
        case .fixFirst: "Fix first"
        case .ready: "Ready"
        case .incomplete(let n): "Not known: \(n) check\(n == 1 ? "" : "s") could not run fully"
        case .notFinal: "No problems found, but the removal list for this version is not final"
        case .targetNotNewer: "Not an upgrade: the target is not newer than the cluster"
        case .versionUnknown: "Not known: the cluster version could not be read"
        }
    }
}

public struct UpgradeReport: Sendable {
    public var clusterID: ClusterID
    public var current: MinorVersion?
    public var gitVersion: String?
    public var target: MinorVersion
    public var findings: [UpgradeFinding]
    public var checks: [UpgradeCheckID: UpgradeCheckState]
    public var generatedAt: Date

    public init(clusterID: ClusterID, current: MinorVersion?, gitVersion: String?, target: MinorVersion, findings: [UpgradeFinding],
                checks: [UpgradeCheckID: UpgradeCheckState], generatedAt: Date) {
        self.clusterID = clusterID
        self.current = current
        self.gitVersion = gitVersion
        self.target = target
        self.findings = findings.sorted { ($0.level, $0.check.rawValue, $0.object, $0.title) < ($1.level, $1.check.rawValue, $1.object, $1.title) }
        self.checks = checks
        self.generatedAt = generatedAt
    }

    /// Checks that did not run fully, in run order. A check with no state did not run at all.
    public var gaps: [(check: UpgradeCheckID, state: UpgradeCheckState)] {
        UpgradeCheckID.allCases.compactMap { id in
            let state = checks[id] ?? .notChecked("It did not run.")
            return state == .done ? nil : (id, state)
        }
    }

    /// Shown with every result: the metric behind ``UpgradeCheckID/liveRequests`` belongs to one process.
    public static let liveRequestsScope = "Calls to removed APIs are counted only by the one API server that answered, since it started."

    /// Whether every removal up to the target is known.
    public var isFinal: Bool { target <= KubeDeprecations.knownThrough }

    public var tableNote: String {
        let known = "Removed APIs are known up to \(KubeDeprecations.knownThrough)."
        return isFinal ? known : known + " For \(target) only the removals announced so far are listed, and the list is not final."
    }

    /// Removals already announced for releases after the table's, up to the target, whether or not this cluster uses them.
    public var announced: [DeprecatedAPI] {
        KubeDeprecations.table.filter { $0.removedIn > KubeDeprecations.knownThrough && $0.removedIn <= target }
            .sorted { ($0.removedIn, $0.apiVersion, $0.kind) < ($1.removedIn, $1.apiVersion, $1.kind) }
    }

    /// "Ready" needs a known version, a newer target the table covers and every check run fully. Problems found are shown either way.
    public var verdict: UpgradeVerdict {
        if let current, target <= current { return .targetNotNewer }
        if findings.contains(where: { $0.level == .blocks }) { return .blocked }
        if findings.contains(where: { $0.level == .fixFirst }) { return .fixFirst }
        if current == nil { return .versionUnknown }
        if !gaps.isEmpty { return .incomplete(gaps.count) }
        return isFinal ? .ready : .notFinal
    }

    /// The targets a person can choose: the next minor up to the newest the table knows.
    public static func targets(current: MinorVersion) -> [MinorVersion] {
        let first = current.next
        // A version from the server can be anything (`v0.50.0`): only a range that runs forward within one major is built.
        guard first.major == KubeDeprecations.knownThrough.major, first.minor <= KubeDeprecations.knownThrough.minor else { return [first] }
        return (first.minor...KubeDeprecations.knownThrough.minor).map { MinorVersion(first.major, $0) }
    }

    public func markdown(clusterName: String) -> String {
        func clean(_ s: String) -> String {
            var out = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            for c in ["\\", "`", "*", "_", "[", "]", "<", ">", "|"] { out = out.replacingOccurrences(of: c, with: "\\" + c) }
            return out
        }
        var lines = ["# Upgrade check: \(clean(clusterName))", "",
                     "Current: \(current?.description ?? "unknown"). Target: \(target). Result: \(verdict.title).",
                     tableNote, Self.liveRequestsScope]
        for level in UpgradeFindingLevel.allCases {
            let group = findings.filter { $0.level == level }
            guard !group.isEmpty else { continue }
            lines += ["", "## \(level.title)", ""]
            for f in group {
                lines.append("- **\(clean(f.object))**: \(clean(f.title))" + (f.replacement.map { " Replacement: \(clean($0))." } ?? "") + " \(clean(f.action))")
            }
        }
        if !announced.isEmpty {
            lines += ["", "## Announced removals after \(KubeDeprecations.knownThrough)", ""]
            for api in announced { lines.append("- \(clean("\(api.apiVersion) \(api.kind)")): removed in \(api.removedIn)") }
        }
        if !gaps.isEmpty {
            lines += ["", "## Not checked", ""]
            for gap in gaps { lines.append("- \(gap.check.title): \(clean(gap.state.reason ?? ""))") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
