import Foundation

/// The switches of a comparison.
public struct SpyglassOptions: Sendable, Hashable {
    /// Ignore the namespace, the labels and annotations Helm adds, and the registry an image is pulled from: what two
    /// environments differ in by construction.
    public var ignoreEnvironment: Bool

    public init(ignoreEnvironment: Bool = true) { self.ignoreEnvironment = ignoreEnvironment }
}

/// Removes what differs between two clusters without anybody having chosen it: server bookkeeping, addresses the cluster
/// assigns, rollout hashes, and fields that are only the default some server version writes out.
public enum SpyglassNormalizer {
    static let lastApplied = "kubectl.kubernetes.io/last-applied-configuration"

    private static let noiseAnnotations: Set<String> = [
        lastApplied, "deployment.kubernetes.io/revision", "kubectl.kubernetes.io/restartedAt", "deprecated.daemonset.template.generation",
        "autoscaling.alpha.kubernetes.io/conditions", "autoscaling.alpha.kubernetes.io/current-metrics",
    ]
    private static let noiseLabels: Set<String> = [
        "pod-template-hash", "controller-revision-hash", "pod-template-generation", "controller-uid", "batch.kubernetes.io/controller-uid",
    ]

    /// Applied to every object before it is compared, whatever the switches say.
    public static func base(_ object: JSONValue) -> JSONValue {
        var v = YAMLNormalizer.editable(object)
        clean(metadata: &v, at: "metadata")
        if case .object(var meta)? = v["metadata"] {
            if case .array(let owners)? = meta["ownerReferences"] {
                meta["ownerReferences"] = .array(owners.map { var o = $0; o["uid"] = nil; return o })
            }
            v["metadata"] = .object(meta)
        }
        switch v["kind"]?.stringValue {
        case "Deployment":
            drop(&v, "spec.progressDeadlineSeconds", if: 600)
            drop(&v, "spec.revisionHistoryLimit", if: 10)
            drop(&v, "spec.strategy", if: ["type": "RollingUpdate", "rollingUpdate": ["maxSurge": "25%", "maxUnavailable": "25%"]])
            template(&v, at: "spec.template")
        case "StatefulSet":
            drop(&v, "spec.revisionHistoryLimit", if: 10)
            drop(&v, "spec.podManagementPolicy", if: "OrderedReady")
            drop(&v, "spec.updateStrategy", if: ["type": "RollingUpdate", "rollingUpdate": ["partition": 0]])
            drop(&v, "spec.persistentVolumeClaimRetentionPolicy", if: ["whenDeleted": "Retain", "whenScaled": "Retain"])
            template(&v, at: "spec.template")
        case "DaemonSet":
            drop(&v, "spec.revisionHistoryLimit", if: 10)
            drop(&v, "spec.updateStrategy", if: ["type": "RollingUpdate", "rollingUpdate": ["maxSurge": 0, "maxUnavailable": 1]])
            template(&v, at: "spec.template")
        case "CronJob":
            drop(&v, "spec.concurrencyPolicy", if: "Allow")
            drop(&v, "spec.successfulJobsHistoryLimit", if: 3)
            drop(&v, "spec.failedJobsHistoryLimit", if: 1)
            drop(&v, "spec.suspend", if: false)
            clean(metadata: &v, at: "spec.jobTemplate.metadata")
            template(&v, at: "spec.jobTemplate.spec.template")
        case "Service":
            service(&v)
        default:
            break
        }
        for path in ["spec.selector.matchLabels", "spec.jobTemplate.spec.selector.matchLabels"] { removeLabels(&v, at: path) }
        return v
    }

    /// The part the "ignore" switch controls. It runs on the masked tree, so switching it needs no new read.
    static func apply(_ options: SpyglassOptions, to object: JSONValue) -> JSONValue {
        guard options.ignoreEnvironment else { return object }
        var v = object
        v.setValue(nil, at: "metadata.namespace")
        // Which address families a Service gets follows from how its cluster is set up.
        if v["kind"]?.stringValue == "Service" { v.setValue(nil, at: "spec.ipFamilies") }
        for path in ["metadata", "spec.template.metadata", "spec.jobTemplate.metadata", "spec.jobTemplate.spec.template.metadata"] {
            stripHelm(&v, at: path)
        }
        for path in ["spec.template.spec", "spec.jobTemplate.spec.template.spec"] {
            guard var spec = v.value(at: path) else { continue }
            for key in ["containers", "initContainers"] {
                guard case .array(let containers)? = spec[key] else { continue }
                spec[key] = .array(containers.map { container in
                    var c = container
                    if let image = c["image"]?.stringValue, !SpyglassMask.isTag(image) { c["image"] = .string(withoutRegistry(image)) }
                    return c
                })
            }
            v.setValue(spec, at: path)
        }
        return v
    }

    /// `registry.example.com:5000/team/api:1.2` → `team/api:1.2`; Docker Hub's `library/` goes too.
    public static func withoutRegistry(_ image: String) -> String {
        var parts = image.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count > 1, parts[0].contains(".") || parts[0].contains(":") || parts[0] == "localhost" { parts.removeFirst() }
        if parts.count == 2, parts[0] == "library" { parts.removeFirst() }
        return parts.joined(separator: "/")
    }

    private static func stripHelm(_ v: inout JSONValue, at path: String) {
        guard case .object(var meta)? = v.value(at: path) else { return }
        if case .object(var labels)? = meta["labels"] {
            for key in ["helm.sh/chart", "chart", "heritage"] { labels[key] = nil }
            if labels["app.kubernetes.io/managed-by"]?.stringValue == "Helm" { labels["app.kubernetes.io/managed-by"] = nil }
            meta["labels"] = labels.isEmpty ? nil : .object(labels)
        }
        if case .object(var annotations)? = meta["annotations"] {
            for key in annotations.keys where key.hasPrefix("meta.helm.sh/") || key.hasPrefix("checksum/") { annotations[key] = nil }
            meta["annotations"] = annotations.isEmpty ? nil : .object(annotations)
        }
        v.setValue(.object(meta), at: path)
    }

    private static func clean(metadata v: inout JSONValue, at path: String) {
        guard case .object(var meta)? = v.value(at: path) else { return }
        if meta["creationTimestamp"]?.isNull == true { meta["creationTimestamp"] = nil }
        if case .object(var annotations)? = meta["annotations"] {
            for key in noiseAnnotations { annotations[key] = nil }
            meta["annotations"] = annotations.isEmpty ? nil : .object(annotations)
        }
        if case .object(var labels)? = meta["labels"] {
            for key in noiseLabels { labels[key] = nil }
            meta["labels"] = labels.isEmpty ? nil : .object(labels)
        }
        v.setValue(.object(meta), at: path)
    }

    private static func removeLabels(_ v: inout JSONValue, at path: String) {
        guard case .object(var labels)? = v.value(at: path) else { return }
        for key in noiseLabels { labels[key] = nil }
        v.setValue(.object(labels), at: path)
    }

    private static func drop(_ v: inout JSONValue, _ path: String, if fallback: JSONValue) {
        if v.value(at: path) == fallback { v.setValue(nil, at: path) }
    }

    private static func service(_ v: inout JSONValue) {
        for path in ["spec.clusterIP", "spec.clusterIPs", "spec.healthCheckNodePort"] {
            // "None" is a choice (a headless Service), not an assigned address.
            if path == "spec.clusterIP", v.value(at: path)?.stringValue == "None" { continue }
            v.setValue(nil, at: path)
        }
        drop(&v, "spec.sessionAffinity", if: "None")
        drop(&v, "spec.type", if: "ClusterIP")
        drop(&v, "spec.internalTrafficPolicy", if: "Cluster")
        drop(&v, "spec.ipFamilyPolicy", if: "SingleStack")
        if case .array(let ports)? = v.value(at: "spec.ports") {
            v.setValue(.array(ports.map { port in
                var p = port
                p["nodePort"] = nil
                if p["protocol"] == "TCP" { p["protocol"] = nil }
                if let number = p["port"], p["targetPort"] == number { p["targetPort"] = nil }
                return p
            }), at: "spec.ports")
        }
    }

    private static func template(_ v: inout JSONValue, at path: String) {
        clean(metadata: &v, at: path + ".metadata")
        if case .object(let meta)? = v.value(at: path + ".metadata"), meta.isEmpty { v.setValue(nil, at: path + ".metadata") }
        guard var spec = v.value(at: path + ".spec") else { return }
        drop(&spec, "terminationGracePeriodSeconds", if: 30)
        drop(&spec, "dnsPolicy", if: "ClusterFirst")
        drop(&spec, "restartPolicy", if: "Always")
        drop(&spec, "schedulerName", if: "default-scheduler")
        drop(&spec, "securityContext", if: [:])
        drop(&spec, "enableServiceLinks", if: true)
        if let account = spec["serviceAccountName"], spec["serviceAccount"] == account { spec["serviceAccount"] = nil }
        for key in ["containers", "initContainers"] {
            guard case .array(let containers)? = spec[key] else { continue }
            spec[key] = .array(containers.map(container))
        }
        if case .array(let volumes)? = spec["volumes"] {
            spec["volumes"] = .array(volumes.map { volume in
                var out = volume
                for source in ["configMap", "secret", "projected", "downwardAPI"] where out[source] != nil {
                    var s = out[source] ?? .null
                    drop(&s, "defaultMode", if: 420)
                    out[source] = s
                }
                return out
            })
        }
        v.setValue(spec, at: path + ".spec")
    }

    private static func container(_ value: JSONValue) -> JSONValue {
        var c = value
        drop(&c, "terminationMessagePath", if: "/dev/termination-log")
        drop(&c, "terminationMessagePolicy", if: "File")
        drop(&c, "resources", if: [:])
        if let image = c["image"]?.stringValue {
            let last = image.split(separator: "/").last.map(String.init) ?? image
            let latest = !image.contains("@") && (!last.contains(":") || last.hasSuffix(":latest"))
            drop(&c, "imagePullPolicy", if: .string(latest ? "Always" : "IfNotPresent"))
        }
        if case .array(let ports)? = c["ports"] {
            c["ports"] = .array(ports.map { var p = $0; drop(&p, "protocol", if: "TCP"); return p })
        }
        for probe in ["livenessProbe", "readinessProbe", "startupProbe"] where c[probe] != nil {
            var p = c[probe] ?? .null
            drop(&p, "failureThreshold", if: 3)
            drop(&p, "periodSeconds", if: 10)
            drop(&p, "successThreshold", if: 1)
            drop(&p, "timeoutSeconds", if: 1)
            drop(&p, "httpGet.scheme", if: "HTTP")
            c[probe] = p
        }
        return c
    }
}
