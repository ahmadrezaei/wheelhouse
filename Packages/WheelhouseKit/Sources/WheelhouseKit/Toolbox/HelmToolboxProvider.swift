import Foundation

/// The Helm read tools: `helm_list_releases`, `helm_get_release` (Beacon) and `helm_release` (First Mate).
///
/// Lists come from release-record metadata only. One release is decoded on demand, and what leaves is a description of it: values are
/// masked, and the manifest is reduced to object names because it can contain Secrets.
public struct HelmToolboxProvider: ToolboxExtensionProviding {
    public static let maxReleases = 200
    public static let maxHistory = 10
    public static let maxObjects = 200
    private let cache: DecodedReleaseCache

    public init(cache: DecodedReleaseCache = .shared) { self.cache = cache }

    public var tools: Set<ReadTool> { [.helmRelease, .helmListReleases, .helmGetRelease] }

    public func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue {
        let namespace = input["namespace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if let namespace, !KubeNames.isDNSLabel(namespace) { throw KubeError.invalid(message: "namespace must be a DNS label.", causes: []) }
        switch tool {
        case .helmListReleases: return try await list(cluster, access, namespace)
        case .helmRelease, .helmGetRelease: return try await get(cluster, access, namespace, input, redactor)
        default: throw KubeError.unsupported("Unknown Helm tool.")
        }
    }

    private func list(_ cluster: ClusterConfig, _ access: ReadOnlyKubeAccess, _ namespace: String?) async throws -> JSONValue {
        let listing = try await HelmReleaseCatalog.load(list: access.listMetadata, namespace: namespace)
        if let refusal = Self.refusal(listing) { return refusal }
        let shown = listing.releases.prefix(Self.maxReleases)
        var out: JSONValue = ["cluster": .string(cluster.id), "total": .int(listing.releases.count),
                              "items": .array(shown.map { Self.revision($0.current, named: true) })]
        if shown.count < listing.releases.count { out["omitted"] = .int(listing.releases.count - shown.count) }
        return out
    }

    private func get(_ cluster: ClusterConfig, _ access: ReadOnlyKubeAccess, _ namespace: String?, _ input: JSONValue, _ redactor: Redactor) async throws -> JSONValue {
        guard let name = input["release"]?.stringValue, KubeNames.isObjectName(name) else { throw KubeError.invalid(message: "release is not a valid Helm release name.", causes: []) }
        let listing = try await HelmReleaseCatalog.load(list: access.listMetadata, namespace: namespace, labelSelector: "\(HelmReleaseCatalog.labelSelector),name=\(name)")
        if let refusal = Self.refusal(listing) { return refusal }
        let matches = listing.releases.filter { $0.name == name }
        guard let summary = matches.first else { return ["error": "release_not_found", "message": .string("No Helm release “\(name)” was found.")] }
        if matches.count > 1 {
            return ["error": "ambiguous_release", "message": "Several namespaces have a release with this name. Give a namespace.",
                    "namespaces": .array(matches.map { .string($0.namespace) })]
        }
        var wanted = summary.current
        if let revision = input["revision"]?.intValue {
            guard let found = summary.history.first(where: { $0.revision == revision }) else {
                return ["error": "revision_not_found", "message": .string("Revision \(revision) of \(name) is not stored."),
                        "revisions": .array(summary.history.prefix(Self.maxHistory).map { .int($0.revision) })]
            }
            wanted = found
        }
        let release = try await HelmReleaseReader(get: access.getRaw, cluster: cluster.id, cache: cache).read(wanted)
        let meta = release.chart.metadata
        var chart: JSONValue = ["name": .string(meta.name), "version": .string(meta.version)]
        if let app = meta.appVersion { chart["app_version"] = .string(app) }
        if let text = meta.description { chart["description"] = .string(String(text.prefix(300))) }
        let objects = HelmManifest.objects(in: release.manifest)
        var out = Self.revision(wanted, named: true)
        out["cluster"] = .string(cluster.id)
        out["chart"] = chart
        if !release.info.description.isEmpty { out["description"] = .string(redactor.redact(String(release.info.description.prefix(1_000)))) }
        if !release.info.notes.isEmpty { out["notes"] = .string(redactor.redact(String(release.info.notes.prefix(4_000)))) }
        out["values"] = redactor.values(HelmValuesMask.masked(release.config))
        out["object_count"] = .int(objects.count)
        out["objects"] = .array(objects.prefix(Self.maxObjects).map { .string($0.id) })
        if !release.hooks.isEmpty { out["hooks"] = .array(release.hooks.prefix(50).map { .string("\($0.kind)/\($0.name)") }) }
        out["history"] = .array(summary.history.prefix(Self.maxHistory).map { Self.revision($0, named: false) })
        return out
    }

    private static func refusal(_ listing: HelmReleaseListing) -> JSONValue? {
        guard case .forbidden(let namespace)? = listing.failure else { return nil }
        return ["error": "forbidden", "message": .string("The current identity may not list release storage in \(namespace ?? "every namespace"). Try one namespace.")]
    }

    private static func revision(_ r: HelmRevisionSummary, named: Bool) -> JSONValue {
        var out: JSONValue = ["revision": .int(r.revision), "status": .string(r.status.rawValue)]
        if named {
            out["name"] = .string(r.name)
            out["namespace"] = .string(r.namespace)
        }
        if let at = r.modifiedAt { out["modified"] = .string(at.formatted(.iso8601)) }
        return out
    }
}
