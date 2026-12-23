import Foundation

/// The `gitops_status` tool: Flux and Argo CD applications (and Flux sources) with sync, health and revision. One list per installed kind.
public struct GitOpsToolboxProvider: ToolboxExtensionProviding {
    public static let maxItems = 200
    static let pageLimit = 500

    public init() {}

    public var tools: Set<ReadTool> { [.gitopsStatus] }

    public func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue {
        guard tool == .gitopsStatus else { throw KubeError.unsupported("Unknown GitOps tool.") }
        let namespace = input["namespace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if let namespace, !KubeNames.isDNSLabel(namespace) { throw KubeError.invalid(message: "namespace must be a DNS label.", causes: []) }
        let detection = GitOpsDetection.detect(try await access.discovery())
        guard detection.isPresent else {
            return ["cluster": .string(cluster.id), "flux": false, "argocd": false, "total": 0, "items": [], "message": "Neither Flux nor Argo CD is installed in this cluster."]
        }
        var apps: [GitOpsApp] = []
        var unread: [JSONValue] = []
        var partial = false
        for kind in detection.appKinds + detection.fluxSources {
            do {
                let list = try await access.listRaw(kind, namespace, ListOptions(limit: Self.pageLimit))
                apps += (list["items"]?.arrayValue ?? []).compactMap { GitOpsApp(raw: $0, kind: kind) }
                if !(list.value(at: "metadata.continue")?.stringValue ?? "").isEmpty { partial = true }
            } catch let error as KubeError {
                // One kind the identity may not list does not hide the others, but it is said.
                unread.append(["kind": .string(kind.kind), "message": .string(error.summary)])
            }
        }
        let problems = apps.filter { $0.isProblem || $0.suspended }
        let wanted = (input["problems_only"]?.boolValue == true ? problems : apps).sorted(by: GitOpsApp.problemsFirst)
        let shown = wanted.prefix(Self.maxItems)
        var out: JSONValue = ["cluster": .string(cluster.id), "flux": .bool(detection.hasFlux), "argocd": .bool(detection.hasArgo),
                              "total": .int(apps.count), "problems": .int(problems.count), "items": .array(shown.map { Self.item($0, redactor) })]
        if shown.count < wanted.count { out["omitted"] = .int(wanted.count - shown.count) }
        if partial { out["partial"] = true }
        if !unread.isEmpty { out["not_readable"] = .array(unread) }
        return out
    }

    private static func item(_ app: GitOpsApp, _ redactor: Redactor) -> JSONValue {
        var out: JSONValue = ["controller": .string(app.tool == .flux ? "flux" : "argocd"), "kind": .string(app.kind.kind), "name": .string(app.name),
                              "sync": .string(app.sync.rawValue), "health": .string(app.health.rawValue), "suspended": .bool(app.suspended)]
        func add(_ field: String, _ value: String?) { if let value, !value.isEmpty { out[field] = .string(value) } }
        add("namespace", app.namespace)
        add("project", app.project)
        add("source", redactor.redact(withoutUserInfo(app.source)))
        add("target_revision", app.targetRevision)
        add("live_revision", app.liveRevision)
        add("last_activity", app.lastActivity?.formatted(.iso8601))
        add("message", app.message.map { redactor.redact(String($0.prefix(500))) })
        return out
    }

    /// The display text of a source has no scheme, so the redactor cannot see `user:password@host` as a URL. `git@host:path` is kept.
    static func withoutUserInfo(_ source: String) -> String {
        let start = source.range(of: "://")?.upperBound ?? source.startIndex
        let end = source[start...].firstIndex(of: "/") ?? source.endIndex
        guard let at = source[start..<end].lastIndex(of: "@"), source[start..<at].contains(":") else { return source }
        return String(source[..<start]) + String(source[source.index(after: at)...])
    }
}
