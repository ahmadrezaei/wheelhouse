import Foundation

/// The `survey_findings` tool: the RBAC and workload findings of one cluster, most severe first.
///
/// The report comes from a lookup injected at construction, so this type never touches a client. A report lists a dozen kinds across the
/// cluster, so it is kept for a minute: an agent that narrows its question does not scan again.
public struct SurveyToolboxProvider: ToolboxExtensionProviding {
    public typealias Lookup = @Sendable (ClusterConfig) async -> SurveyReport?
    public typealias Risks = @Sendable () async -> AcceptedRiskBook
    public static let defaultLimit = 50
    public static let maxLimit = 200
    public static let lifetime: Duration = .seconds(60)

    private let reports: Reports
    private let risks: Risks

    public init(risks: @escaping Risks = { AcceptedRiskBook() }, report lookup: @escaping Lookup) {
        self.risks = risks
        reports = Reports(lookup: lookup)
    }

    public var tools: Set<ReadTool> { [.surveyFindings] }

    public func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue {
        guard tool == .surveyFindings else { throw KubeError.unsupported("Unknown Survey tool.") }
        let namespace = input["namespace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        var floor = Severity.unknown
        if let text = input["severity"]?.stringValue, !text.isEmpty {
            guard let severity = Severity(rawValue: text.lowercased()) else { throw KubeError.invalid(message: "severity must be critical, high, medium or low.", causes: []) }
            floor = severity
        }
        guard let report = await reports.report(for: cluster) else { return ["error": "survey_unavailable", "message": "The cluster could not be surveyed."] }
        let book = await risks()
        let inScope = report.findings.filter { (namespace == nil || $0.namespace == namespace) && $0.severity.rank <= floor.rank }
        let open = inScope.filter { !book.status(of: $0).isAccepted }
        let limit = min(max(input["limit"]?.intValue ?? Self.defaultLimit, 1), Self.maxLimit)
        let shown = open.prefix(limit)
        var counts: [String: JSONValue] = [:]
        for (severity, count) in report.counts(open) { counts[severity.rawValue] = .int(count) }
        var out: JSONValue = ["cluster": .string(cluster.id), "generated": .string(report.generatedAt.formatted(.iso8601)), "total": .int(open.count),
                              "accepted": .int(inScope.count - open.count), "by_severity": .object(counts),
                              "items": .array(shown.map { Self.item($0, report, redactor) })]
        if shown.count < open.count { out["omitted"] = .int(open.count - shown.count) }
        if !report.limitations.isEmpty { out["limitations"] = .array(report.limitations.map { .string($0.message) }) }
        return out
    }

    private static func item(_ f: SecurityFinding, _ report: SurveyReport, _ redactor: Redactor) -> JSONValue {
        var out: JSONValue = ["rule": .string(f.ruleID), "severity": .string(f.severity.rawValue), "kind": .string(f.object.kind), "name": .string(f.object.name),
                              "title": .string(f.title), "evidence": .array(f.evidence.prefix(5).map { .string(redactor.redact(String($0.prefix(300)))) })]
        if let namespace = f.namespace ?? f.object.namespace { out["namespace"] = .string(namespace) }
        if !f.containers.isEmpty { out["containers"] = .array(f.containers.prefix(20).map { .string($0) }) }
        if let tool = report.managingTool(for: f) { out["managed_by"] = .string(tool) }
        return out
    }

    /// One report per cluster, shared by calls that arrive while it is being made.
    private actor Reports {
        private struct Entry { let made: ContinuousClock.Instant; let task: Task<SurveyReport?, Never> }
        private let lookup: Lookup
        private var entries: [ClusterID: Entry] = [:]
        init(lookup: @escaping Lookup) { self.lookup = lookup }

        func report(for cluster: ClusterConfig) async -> SurveyReport? {
            let now = ContinuousClock.now
            entries = entries.filter { now - $0.value.made < SurveyToolboxProvider.lifetime }
            if let entry = entries[cluster.id] { return await entry.task.value }
            let lookup = lookup
            let task = Task { await lookup(cluster) }
            entries[cluster.id] = Entry(made: now, task: task)
            let report = await task.value
            if report == nil { entries[cluster.id] = nil }       // a failure is not remembered
            return report
        }
    }
}
