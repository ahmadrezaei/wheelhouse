import Foundation

/// Sample telemetry for Demo mode: one deprecated API a client still calls, and volume usage for the claims the sample pods mount.
extension DemoKubeClient {
    public func telemetry(_ request: ClusterTelemetry) async throws -> Data {
        switch request {
        case .deprecatedAPIRequests:
            return Data("""
            # TYPE apiserver_requested_deprecated_apis gauge
            apiserver_requested_deprecated_apis{group="flowcontrol.apiserver.k8s.io",removed_release="1.32",resource="flowschemas",subresource="",version="v1beta3"} 1

            """.utf8)
        case .nodeStatsSummary(let node):
            let pods = try await listRaw(.pod, namespace: nil, options: ListOptions())["items"]?.arrayValue ?? []
            let claims = try await listRaw(.persistentVolumeClaim, namespace: nil, options: ListOptions())["items"]?.arrayValue ?? []
            var sizes: [String: Double] = [:]
            for claim in claims {
                let key = "\(claim.value(at: "metadata.namespace")?.stringValue ?? "")/\(claim.value(at: "metadata.name")?.stringValue ?? "")"
                sizes[key] = claim.value(at: "spec.resources.requests")?["storage"]?.stringValue.flatMap(Quantity.parse) ?? 10_737_418_240
            }
            let summary: [JSONValue] = pods.filter { $0.value(at: "spec.nodeName")?.stringValue == node }.map { pod in
                let namespace = pod.value(at: "metadata.namespace")?.stringValue ?? ""
                let volumes: [JSONValue] = (pod.value(at: "spec.volumes")?.arrayValue ?? []).compactMap { volume in
                    guard let claim = volume.value(at: "persistentVolumeClaim.claimName")?.stringValue, let size = sizes["\(namespace)/\(claim)"] else { return nil }
                    // A stable fill level between 35 % and 94 %, from the claim's name.
                    let level = Double(35 + claim.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) % 60 }) / 100
                    return ["pvcRef": ["name": .string(claim), "namespace": .string(namespace)], "usedBytes": .int(Int(size * level)),
                            "capacityBytes": .int(Int(size))]
                }
                return ["volume": .array(volumes)]
            }
            return try JSONValue.object(["pods": .array(summary)]).data()
        }
    }
}
