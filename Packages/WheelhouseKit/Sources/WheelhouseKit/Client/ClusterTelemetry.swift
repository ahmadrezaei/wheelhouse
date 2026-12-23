import Foundation

/// The telemetry documents Wheelhouse may read (M15). A closed list, so no caller can turn this into a general proxy: only GET, and the only
/// free part is a node name, which must be a DNS subdomain.
public enum ClusterTelemetry: Hashable, Sendable {
    /// The kubelet's `/stats/summary` through the node proxy: volume, pod and node usage. Needs `get` on `nodes/proxy`.
    case nodeStatsSummary(node: String)
    /// The `apiserver_requested_deprecated_apis` samples of the API server's `/metrics`. Only those lines are kept while reading.
    case deprecatedAPIRequests
}
