import Foundation

/// The `what_changed` tool: the Logbook of one cluster, newest first. Changes made from this Mac are not part of it (the local
/// activity log is not cluster data).
public struct LogbookToolboxProvider: ToolboxExtensionProviding {
    public static let defaultMinutes = 180
    public static let maxMinutes = 10_080
    public static let defaultLimit = 50
    public static let maxLimit = 200
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public var tools: Set<ReadTool> { [.whatChanged] }

    public func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue {
        guard tool == .whatChanged else { throw KubeError.unsupported("Unknown Logbook tool.") }
        let namespace = input["namespace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if let namespace, !KubeNames.isDNSLabel(namespace) { throw KubeError.invalid(message: "namespace must be a DNS label.", causes: []) }
        let object = input["object_name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if let object, !KubeNames.isObjectName(object) { throw KubeError.invalid(message: "object_name is not a valid Kubernetes name.", causes: []) }
        let minutes = min(max(input["since_minutes"]?.intValue ?? Self.defaultMinutes, 1), Self.maxMinutes)
        let limit = min(max(input["limit"]?.intValue ?? Self.defaultLimit, 1), Self.maxLimit)

        let reads = LogbookReads(discovery: access.discovery, listRaw: access.listRaw, listEdits: access.listEdits, listMetadata: access.listMetadataCapped)
        let snapshot = try await LogbookLoader.load(reads, cluster: cluster.id, namespace: namespace)
        let query = LogbookTimeline.Query(since: now().addingTimeInterval(-Double(minutes) * 60), namespace: namespace,
                                          focus: object.map { LogbookTimeline.Focus(namespace: namespace, name: $0) })
        let page = LogbookTimeline.page(snapshot.timeline(), query: query, limit: limit)

        var out: JSONValue = ["cluster": .string(cluster.id), "since_minutes": .int(minutes), "total": .int(page.total),
                              "entries": .array(page.entries.map { Self.item($0, redactor) }), "note": .string(LogbookTimeline.honestyNote)]
        if page.total > page.entries.count { out["omitted"] = .int(page.total - page.entries.count) }
        if !snapshot.problems.isEmpty {
            out["not_readable"] = .array(snapshot.problems.map { ["source": .string($0.source), "message": .string(redactor.redact($0.message))] })
        }
        return out
    }

    private static func item(_ entry: LogbookEntry, _ redactor: Redactor) -> JSONValue {
        var out: JSONValue = ["time": .string(entry.time.formatted(.iso8601)), "kind": .string(entry.kind.rawValue),
                              "severity": .string(entry.severity.rawValue), "title": .string(redactor.redact(entry.title))]
        if let object = entry.object {
            out["object"] = .string(object.display)
            if let namespace = object.namespace { out["namespace"] = .string(namespace) }
        }
        if !entry.detail.isEmpty { out["detail"] = .string(redactor.redact(entry.detail)) }
        if entry.count > 1 { out["count"] = .int(entry.count) }
        if let cause = entry.cause { out["possible_cause"] = .string(redactor.redact(cause)) }
        return out
    }
}
