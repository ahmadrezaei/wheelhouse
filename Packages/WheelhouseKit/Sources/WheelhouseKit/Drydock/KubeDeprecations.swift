import Foundation

/// A Kubernetes minor version such as 1.33. Vendor forms (`v1.33.4-gke.100`, `33+`) are accepted.
public struct MinorVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int

    public init(_ major: Int, _ minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// `1.33`, `v1.33.4-gke.100`, `v1.31.4+k3s1`. Nil for anything that does not start with two numbers.
    public init?(_ text: some StringProtocol) {
        var rest = Substring(text.prefix(64)).drop { $0 == " " }
        if rest.first == "v" { rest = rest.dropFirst() }
        let digits: (Substring) -> Int? = { d in (1...3).contains(d.count) ? Int(d) : nil }
        let majorText = rest.prefix { $0.isASCII && $0.isNumber }
        rest = rest.dropFirst(majorText.count)
        guard rest.first == ".", let major = digits(majorText) else { return nil }
        rest = rest.dropFirst()
        let minorText = rest.prefix { $0.isASCII && $0.isNumber }
        guard let minor = digits(minorText) else { return nil }
        self.init(major, minor)
    }

    /// From the `major` / `minor` fields (`33+` on some providers), falling back to `gitVersion`.
    public init?(kubeVersion v: KubeVersion) {
        let number: (String?) -> Int? = { text in
            let d = (text ?? "").prefix { $0.isASCII && $0.isNumber }
            return (1...3).contains(d.count) ? Int(d) : nil
        }
        if let major = number(v.major), let minor = number(v.minor) { self.init(major, minor); return }
        self.init(v.gitVersion)
    }

    public var next: MinorVersion { MinorVersion(major, minor + 1) }
    public var description: String { "\(major).\(minor)" }
    public static func < (a: MinorVersion, b: MinorVersion) -> Bool { (a.major, a.minor) < (b.major, b.minor) }
}

/// One built-in API version that a Kubernetes release stopped serving.
public struct DeprecatedAPI: Hashable, Sendable {
    /// `group/version`, or `v1` style for the core group.
    public var apiVersion: String
    public var kind: String
    public var deprecatedIn: MinorVersion?
    public var removedIn: MinorVersion
    /// The `group/version` to move to; nil when the source names none.
    public var replacement: String?
    public var note: String
}

/// The removed built-in APIs, from two official sources.
///
/// Releases up to 1.32 are written out below by hand. Later ones are in `KubeDeprecations+Generated.swift`, made by
/// `scripts/gen-kube-deprecations.py` from the lifecycle files of the newest stable release; it also holds ``knownThrough``.
/// Where both sources have a row the releases agree; where replacements differ the guide wins.
///
/// Source of the group/version/kind, removal release, replacement and notes: the Kubernetes "Deprecated API Migration Guide",
/// https://kubernetes.io/docs/reference/using-api/deprecation-guide/ (read 2026-12-23; the page was last updated for v1.32).
/// The "deprecated in" releases are not on that page: they come from the `zz_generated.prerelease-lifecycle.go` files of
/// kubernetes/kubernetes at the last tags that still carried each type (v1.21.0 to v1.31.0), read the same day.
public enum KubeDeprecations {
    public static let sourceURL = "https://kubernetes.io/docs/reference/using-api/deprecation-guide/"
    public static func entry(apiVersion: String, kind: String) -> DeprecatedAPI? { index["\(apiVersion)|\(kind)"] }

    private static let index = Dictionary(table.map { ("\($0.apiVersion)|\($0.kind)", $0) }, uniquingKeysWith: { a, _ in a })

    public static let table: [DeprecatedAPI] = {
        var out: [DeprecatedAPI] = []
        func add(_ apiVersion: String, _ kinds: [String], deprecated: Int?, removed: Int, to replacement: String?, _ note: String = "") {
            for kind in kinds {
                out.append(DeprecatedAPI(apiVersion: apiVersion, kind: kind, deprecatedIn: deprecated.map { MinorVersion(1, $0) },
                                         removedIn: MinorVersion(1, removed), replacement: replacement, note: note))
            }
        }
        let flowNote = "Since v1, nominalConcurrencyShares defaults to 30 only when unset; an explicit 0 is kept."
        let flow = ["FlowSchema", "PriorityLevelConfiguration"]
        add("flowcontrol.apiserver.k8s.io/v1beta3", flow, deprecated: 29, removed: 32, to: "flowcontrol.apiserver.k8s.io/v1", flowNote)
        add("flowcontrol.apiserver.k8s.io/v1beta2", flow, deprecated: 26, removed: 29, to: "flowcontrol.apiserver.k8s.io/v1",
            "assuredConcurrencyShares is now nominalConcurrencyShares.")
        add("storage.k8s.io/v1beta1", ["CSIStorageCapacity"], deprecated: 24, removed: 27, to: "storage.k8s.io/v1")
        add("flowcontrol.apiserver.k8s.io/v1beta1", flow, deprecated: 23, removed: 26, to: "flowcontrol.apiserver.k8s.io/v1beta2")
        let hpaNote = "targetAverageUtilization is now target.averageUtilization with target.type Utilization."
        add("autoscaling/v2beta2", ["HorizontalPodAutoscaler"], deprecated: 23, removed: 26, to: "autoscaling/v2", hpaNote)
        add("batch/v1beta1", ["CronJob"], deprecated: 21, removed: 25, to: "batch/v1")
        add("discovery.k8s.io/v1beta1", ["EndpointSlice"], deprecated: 21, removed: 25, to: "discovery.k8s.io/v1",
            "Use each endpoint's nodeName and zone; topology is now deprecatedTopology.")
        add("events.k8s.io/v1beta1", ["Event"], deprecated: 22, removed: 25, to: "events.k8s.io/v1",
            "involvedObject is now regarding; type is Normal or Warning only.")
        add("autoscaling/v2beta1", ["HorizontalPodAutoscaler"], deprecated: 22, removed: 25, to: "autoscaling/v2", hpaNote)
        add("policy/v1beta1", ["PodDisruptionBudget"], deprecated: 21, removed: 25, to: "policy/v1",
            "An empty selector ({}) now selects every pod in the namespace; before it selected none.")
        add("policy/v1beta1", ["PodSecurityPolicy"], deprecated: 21, removed: 25, to: nil,
            "PodSecurityPolicy is gone. Use Pod Security Admission or an admission webhook.")
        add("node.k8s.io/v1beta1", ["RuntimeClass"], deprecated: 22, removed: 25, to: "node.k8s.io/v1")

        add("admissionregistration.k8s.io/v1beta1", ["MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"], deprecated: 16, removed: 22,
            to: "admissionregistration.k8s.io/v1", "Defaults changed: failurePolicy is Fail, and sideEffects and admissionReviewVersions are required.")
        add("apiextensions.k8s.io/v1beta1", ["CustomResourceDefinition"], deprecated: 16, removed: 22, to: "apiextensions.k8s.io/v1",
            "scope is required, a structural schema is required, and version settings move under spec.versions.")
        add("apiregistration.k8s.io/v1beta1", ["APIService"], deprecated: 19, removed: 22, to: "apiregistration.k8s.io/v1")
        add("authentication.k8s.io/v1beta1", ["TokenReview"], deprecated: 19, removed: 22, to: "authentication.k8s.io/v1")
        add("authorization.k8s.io/v1beta1", ["LocalSubjectAccessReview", "SelfSubjectAccessReview", "SubjectAccessReview", "SelfSubjectRulesReview"],
            deprecated: 19, removed: 22, to: "authorization.k8s.io/v1", "spec.group is now spec.groups.")
        add("certificates.k8s.io/v1beta1", ["CertificateSigningRequest"], deprecated: 19, removed: 22, to: "certificates.k8s.io/v1",
            "signerName and usages are required.")
        add("coordination.k8s.io/v1beta1", ["Lease"], deprecated: 19, removed: 22, to: "coordination.k8s.io/v1")
        let ingressNote = "Backend fields were renamed (service.name, service.port) and pathType is required."
        add("extensions/v1beta1", ["Ingress"], deprecated: 14, removed: 22, to: "networking.k8s.io/v1", ingressNote)
        add("networking.k8s.io/v1beta1", ["Ingress"], deprecated: 19, removed: 22, to: "networking.k8s.io/v1", ingressNote)
        add("networking.k8s.io/v1beta1", ["IngressClass"], deprecated: 19, removed: 22, to: "networking.k8s.io/v1")
        add("rbac.authorization.k8s.io/v1beta1", ["ClusterRole", "ClusterRoleBinding", "Role", "RoleBinding"], deprecated: 17, removed: 22,
            to: "rbac.authorization.k8s.io/v1")
        add("scheduling.k8s.io/v1beta1", ["PriorityClass"], deprecated: 14, removed: 22, to: "scheduling.k8s.io/v1")
        add("storage.k8s.io/v1beta1", ["CSIDriver", "StorageClass", "VolumeAttachment"], deprecated: 19, removed: 22, to: "storage.k8s.io/v1")
        add("storage.k8s.io/v1beta1", ["CSINode"], deprecated: 17, removed: 22, to: "storage.k8s.io/v1")

        add("extensions/v1beta1", ["NetworkPolicy"], deprecated: 9, removed: 16, to: "networking.k8s.io/v1")
        let selectorNote = "spec.selector is required and cannot change."
        add("extensions/v1beta1", ["DaemonSet"], deprecated: 8, removed: 16, to: "apps/v1", selectorNote)
        add("apps/v1beta2", ["DaemonSet"], deprecated: 9, removed: 16, to: "apps/v1", selectorNote)
        add("extensions/v1beta1", ["Deployment", "ReplicaSet"], deprecated: 8, removed: 16, to: "apps/v1", selectorNote)
        add("apps/v1beta1", ["Deployment", "StatefulSet", "ReplicaSet"], deprecated: 8, removed: 16, to: "apps/v1", selectorNote)
        add("apps/v1beta2", ["Deployment", "StatefulSet", "ReplicaSet"], deprecated: 9, removed: 16, to: "apps/v1", selectorNote)
        add("extensions/v1beta1", ["PodSecurityPolicy"], deprecated: 11, removed: 16, to: "policy/v1beta1", "policy/v1beta1 was removed in 1.25.")
        return out + lifecycleRows
    }()
}
