import Foundation

/// Cuts each listed object down to what the Logbook reads, page by page, so that a load of thousands of objects does not hold
/// them whole until it ends. Environment values, other annotations and everything else is dropped here.
enum LogbookTrim {
    private static let labels: Set<String> = [
        "app.kubernetes.io/instance", "argocd.argoproj.io/instance",
        "kustomize.toolkit.fluxcd.io/name", "kustomize.toolkit.fluxcd.io/namespace",
        "helm.toolkit.fluxcd.io/name", "helm.toolkit.fluxcd.io/namespace",
    ]

    private static func keep(_ value: JSONValue, _ keys: [String]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for key in keys { if let v = value[key] { out[key] = v } }
        return out
    }

    static func object(_ object: JSONValue) -> JSONValue {
        var out = keep(object, ["revision"])
        if let meta = object["metadata"] {
            var m = keep(meta, ["name", "namespace", "creationTimestamp", "ownerReferences"])
            if let all = meta["labels"]?.objectValue { m["labels"] = .object(all.filter { labels.contains($0.key) }) }
            if let revision = meta["annotations"]?[RolloutHistory.revisionAnnotation] {
                m["annotations"] = .object([RolloutHistory.revisionAnnotation: revision])
            }
            if let writes = meta["managedFields"]?.arrayValue {
                m["managedFields"] = .array(writes.map { write in
                    var w = keep(write, ["manager", "time", "subresource"])
                    if let fields = write["fieldsV1"]?.objectValue { w["fieldsV1"] = .object(fields.mapValues { _ in .object([:]) }) }
                    return .object(w)
                })
            }
            out["metadata"] = .object(m)
        }
        if let spec = object["spec"] {
            var s = pod(spec)
            if let template = spec["template"]?["spec"] { s["template"] = .object(["spec": .object(pod(template))]) }
            out["spec"] = .object(s)
        }
        if let template = object.value(at: "data.spec.template.spec") {
            out["data"] = .object(["spec": .object(["template": .object(["spec": .object(pod(template))])])])
        }
        if let status = object["status"] {
            out["status"] = .object(keep(status, ["conditions", "containerStatuses", "initContainerStatuses"]))
        }
        return .object(out)
    }

    private static func pod(_ spec: JSONValue) -> [String: JSONValue] {
        var out = keep(spec, ["nodeName", "volumes"])
        for key in ["containers", "initContainers"] {
            guard let containers = spec[key]?.arrayValue else { continue }
            out[key] = .array(containers.map { container in
                var c = keep(container, ["name", "image", "envFrom"])
                if let env = container["env"]?.arrayValue { c["env"] = .array(env.compactMap { e in e["valueFrom"].map { .object(["valueFrom": $0]) } }) }
                return .object(c)
            })
        }
        return out
    }

    static func event(_ raw: JSONValue) -> KubeEvent? {
        guard var event = try? raw.decode(KubeEvent.self) else { return nil }
        event.metadata.annotations = [:]
        event.metadata.labels = [:]
        return event
    }
}
