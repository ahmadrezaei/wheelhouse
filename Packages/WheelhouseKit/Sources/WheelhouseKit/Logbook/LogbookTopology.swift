import Foundation

/// Who owns what, which configs a workload reads, which release or GitOps object manages it and where its pods run.
/// Built from names only: no value of an environment variable or a mounted file is looked at.
public struct LogbookTopology: Sendable, Hashable {
    public struct Workload: Sendable, Hashable {
        /// "ConfigMap/name" and "Secret/name" in the workload's namespace.
        public var configs: Set<String> = []
        /// Release names of Helm-managed workloads.
        public var releases: Set<String> = []
        /// "Kustomization/ns/name", "HelmRelease/ns/name", "Application/name".
        public var gitops: Set<String> = []
        public var nodes: Set<String> = []
    }

    public private(set) var workloads: [LogbookWorkloadKey: Workload] = [:]
    /// "Kind/namespace/name" of an owned object to its top-level workload.
    private var owners: [String: LogbookWorkloadKey] = [:]
    private var podNodes: [String: String] = [:]
    /// The Job of a pod whose Job belongs to a CronJob.
    private var podJobs: [String: String] = [:]
    /// ReplicaSet names by namespace, to place a pod that no longer exists.
    private var replicaSets: [String: [String]] = [:]

    public init() {}

    private static func key(_ kind: String, _ namespace: String, _ name: String) -> String { "\(kind)/\(namespace)/\(name)" }

    private static func controller(_ object: JSONValue) -> (kind: String, name: String)? {
        let refs = object.value(at: "metadata.ownerReferences")?.arrayValue ?? []
        guard let owner = refs.first(where: { $0["controller"]?.boolValue == true }) ?? refs.first,
              let kind = owner["kind"]?.stringValue, let name = owner["name"]?.stringValue else { return nil }
        return (kind, name)
    }

    /// Deployments, StatefulSets, DaemonSets.
    public mutating func add(workloads objects: [JSONValue], kind: String) {
        for object in objects {
            guard let name = object.value(at: "metadata.name")?.stringValue else { continue }
            let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
            let id = LogbookWorkloadKey(kind: kind, namespace: namespace, name: name)
            var workload = workloads[id] ?? Workload()
            workload.configs.formUnion(Self.configs(inPodSpec: object.value(at: "spec.template.spec") ?? .null))
            let labels = object.value(at: "metadata.labels")?.objectValue?.compactMapValues(\.stringValue) ?? [:]
            if let instance = labels["app.kubernetes.io/instance"] {
                workload.releases.insert(instance)
                workload.gitops.insert("Application/\(instance)")
            }
            if let application = labels["argocd.argoproj.io/instance"] { workload.gitops.insert("Application/\(application)") }
            for (group, flux) in [("kustomize.toolkit.fluxcd.io", "Kustomization"), ("helm.toolkit.fluxcd.io", "HelmRelease")] {
                if let owner = labels["\(group)/name"], let ownerNamespace = labels["\(group)/namespace"] {
                    workload.gitops.insert("\(flux)/\(ownerNamespace)/\(owner)")
                    if flux == "HelmRelease" { workload.releases.insert(owner) }
                }
            }
            workloads[id] = workload
        }
    }

    /// Jobs a CronJob made. Add them before the pods.
    public mutating func add(jobs objects: [JSONValue]) {
        for object in objects {
            guard let name = object.value(at: "metadata.name")?.stringValue, let owner = Self.controller(object) else { continue }
            let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
            let id = LogbookWorkloadKey(kind: owner.kind, namespace: namespace, name: owner.name)
            owners[Self.key("Job", namespace, name)] = id
            var workload = workloads[id] ?? Workload()
            workload.configs.formUnion(Self.configs(inPodSpec: object.value(at: "spec.template.spec") ?? .null))
            workloads[id] = workload
        }
    }

    /// ReplicaSets and Jobs: their owner (a Deployment or CronJob) is the workload.
    public mutating func add(replicaSets objects: [JSONValue]) {
        for object in objects {
            guard let name = object.value(at: "metadata.name")?.stringValue, let owner = Self.controller(object) else { continue }
            let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
            owners[Self.key("ReplicaSet", namespace, name)] = LogbookWorkloadKey(kind: owner.kind, namespace: namespace, name: owner.name)
            replicaSets[namespace, default: []].append(name)
        }
    }

    public mutating func add(pods objects: [JSONValue]) {
        for object in objects {
            guard let name = object.value(at: "metadata.name")?.stringValue else { continue }
            let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
            let node = object.value(at: "spec.nodeName")?.stringValue
            if let node { podNodes[Self.key("Pod", namespace, name)] = node }
            guard let owner = Self.controller(object) else { continue }
            let id = owners[Self.key(owner.kind, namespace, owner.name)] ?? LogbookWorkloadKey(kind: owner.kind, namespace: namespace, name: owner.name)
            owners[Self.key("Pod", namespace, name)] = id
            if owner.kind == "Job", id.kind != "Job" { podJobs[Self.key("Pod", namespace, name)] = owner.name }
            var workload = workloads[id] ?? Workload()
            if let node { workload.nodes.insert(node) }
            workload.configs.formUnion(Self.configs(inPodSpec: object["spec"] ?? .null))
            workloads[id] = workload
        }
    }

    /// The workload an object belongs to (itself when it is one).
    public func workload(of object: LogbookObject) -> LogbookWorkloadKey? {
        let namespace = object.namespace ?? ""
        let own = LogbookWorkloadKey(kind: object.kind, namespace: namespace, name: object.name)
        switch object.kind {
        case "Deployment", "StatefulSet", "DaemonSet", "CronJob": return own
        case "Pod":
            if let owner = owners[Self.key("Pod", namespace, object.name)] { return owner }
            // The pod is gone: its ReplicaSet's name is the start of its own.
            guard let rs = replicaSets[namespace]?.filter({ object.name.hasPrefix($0 + "-") }).max(by: { $0.count < $1.count }) else { return nil }
            return owners[Self.key("ReplicaSet", namespace, rs)]
        case "Job": return owners[Self.key("Job", namespace, object.name)] ?? own
        default: return owners[Self.key(object.kind, namespace, object.name)]
        }
    }

    public func node(ofPod name: String, namespace: String) -> String? { podNodes[Self.key("Pod", namespace, name)] }

    public func job(ofPod name: String, namespace: String) -> LogbookWorkloadKey? {
        podJobs[Self.key("Pod", namespace, name)].map { LogbookWorkloadKey(kind: "Job", namespace: namespace, name: $0) }
    }

    /// How ``Workload/gitops`` names an app: Argo CD labels carry no namespace.
    static func gitopsID(kind: String, namespace: String?, name: String) -> String {
        kind == "Application" ? "Application/\(name)" : "\(kind)/\(namespace ?? "")/\(name)"
    }

    public func workloads(managedBy id: String) -> Set<LogbookWorkloadKey> {
        Set(workloads.filter { $0.value.gitops.contains(id) }.keys)
    }

    static func configs(inPodSpec spec: JSONValue) -> Set<String> {
        var out: Set<String> = []
        func add(_ kind: String, _ name: String?) { if let name, !name.isEmpty { out.insert("\(kind)/\(name)") } }
        for volume in spec["volumes"]?.arrayValue ?? [] {
            add("ConfigMap", volume.value(at: "configMap.name")?.stringValue)
            add("Secret", volume.value(at: "secret.secretName")?.stringValue)
            for source in volume.value(at: "projected.sources")?.arrayValue ?? [] {
                add("ConfigMap", source.value(at: "configMap.name")?.stringValue)
                add("Secret", source.value(at: "secret.name")?.stringValue)
            }
        }
        for container in (spec["containers"]?.arrayValue ?? []) + (spec["initContainers"]?.arrayValue ?? []) {
            for from in container["envFrom"]?.arrayValue ?? [] {
                add("ConfigMap", from.value(at: "configMapRef.name")?.stringValue)
                add("Secret", from.value(at: "secretRef.name")?.stringValue)
            }
            for env in container["env"]?.arrayValue ?? [] {
                add("ConfigMap", env.value(at: "valueFrom.configMapKeyRef.name")?.stringValue)
                add("Secret", env.value(at: "valueFrom.secretKeyRef.name")?.stringValue)
            }
        }
        return out
    }
}
