import Foundation

// The Logbook's vocabulary (M15 section 3): one newest-first list of what changed in a cluster. Everything here is pure values;
// no entry ever holds a Secret value or the content of an annotation.

public enum LogbookKind: String, CaseIterable, Sendable, Codable, Hashable {
    case rollout, helm, gitops, configEdit, event, node, restart, wheelhouse

    public var title: String {
        switch self {
        case .rollout: "Rollouts"
        case .helm: "Helm"
        case .gitops: "GitOps"
        case .configEdit: "Config edits"
        case .event: "Events"
        case .node: "Nodes"
        case .restart: "Restarts"
        case .wheelhouse: "From Wheelhouse"
        }
    }

    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

public enum LogbookSeverity: String, Sendable, Codable, Hashable {
    case normal, warning
}

/// The object an entry is about.
public struct LogbookObject: Sendable, Hashable {
    /// "Deployment", "Pod", "Release" (a Helm release), …
    public var kind: String
    public var namespace: String?
    public var name: String
    /// Nil when the kind cannot be opened as a resource (a Helm release, an unknown custom kind).
    public var resourceKind: ResourceKind?

    public init(kind: String, namespace: String? = nil, name: String, resourceKind: ResourceKind? = nil) {
        self.kind = kind
        self.namespace = namespace
        self.name = name
        self.resourceKind = resourceKind
    }

    public init(_ kind: ResourceKind, namespace: String?, name: String) {
        self.init(kind: kind.kind, namespace: kind.namespaced ? namespace : nil, name: name, resourceKind: kind)
    }

    public func ref(cluster: ClusterID) -> ResourceRef? {
        resourceKind.map { ResourceRef(clusterID: cluster, kind: $0, namespace: namespace, name: name) }
    }

    public var display: String { "\(kind)/\(name)" }
}

/// A top-level workload: what "the same workload" means for filtering and causes.
public struct LogbookWorkloadKey: Sendable, Hashable {
    public var kind: String
    public var namespace: String
    public var name: String
    public init(kind: String, namespace: String, name: String) {
        self.kind = kind
        self.namespace = namespace
        self.name = name
    }
}

public struct LogbookEntry: Sendable, Hashable, Identifiable {
    public var id: String
    public var time: Date
    public var kind: LogbookKind
    public var severity: LogbookSeverity
    public var object: LogbookObject?
    public var title: String
    public var detail: String
    public var source: String
    /// How many times a repeated event was seen.
    public var count: Int
    /// True for something that could cause a later problem.
    public var isChange: Bool
    /// When the problem was first seen, for a repeated event (``time`` is the last time).
    public var since: Date?
    public var workload: LogbookWorkloadKey?
    public var node: String?
    /// The problem may be much older than anything known about it (a long crash loop): no cause is claimed.
    public var startUnknown = false
    /// The container of a restart entry.
    public var container: String?
    /// Other workloads this entry concerns (what a GitOps app manages, the Job of a CronJob's pod).
    public var about: Set<LogbookWorkloadKey> = []
    /// Other namespaces this entry concerns, beside its object's.
    public var otherNamespaces: Set<String> = []
    /// "Possible cause: …", worded as possible on purpose.
    public var cause: String?
    public var causeID: String?

    public init(id: String, time: Date, kind: LogbookKind, severity: LogbookSeverity = .normal, object: LogbookObject? = nil, title: String,
                detail: String = "", source: String, count: Int = 1, isChange: Bool = false, since: Date? = nil,
                workload: LogbookWorkloadKey? = nil, node: String? = nil) {
        self.id = id
        self.time = time
        self.kind = kind
        self.severity = severity
        self.object = object
        self.title = title
        self.detail = detail
        self.source = source
        self.count = count
        self.isChange = isChange
        self.since = since
        self.workload = workload
        self.node = node
    }
}

/// A source that could not be read, or was cut, said plainly instead of looking like "nothing changed".
public struct LogbookProblem: Sendable, Hashable, Identifiable {
    public var source: String
    public var message: String
    public var id: String { "\(source): \(message)" }
    public init(source: String, message: String) {
        self.source = source
        self.message = message
    }
}

/// Text that came from a cluster, made safe to show and to hand to a model.
public enum LogbookText {
    public static let maxDetail = 500

    private static let userInfo = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9+.-]*://)(?!‹)[^\s/"']+@"#)

    /// Credentials are removed by the shared redactor, user info in any URL is masked (a bare token too), control characters
    /// are dropped and the result is cut.
    public static func clean(_ text: String, limit: Int = maxDetail) -> String {
        guard !text.isEmpty else { return "" }
        var out = Redactor().redact(String(text.prefix(limit * 4)))
        out = userInfo.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1‹redacted›@")
        let blocked: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        out = String(String.UnicodeScalarView(out.unicodeScalars.map { blocked.contains($0.properties.generalCategory) ? " " : $0 }))
            .trimmingCharacters(in: .whitespaces)
        return out.count > limit ? String(out.prefix(limit)) + "…" : out
    }
}
