import Foundation

/// One side of a compared object, normalised and with everything secret already hidden. The values it was made from are not
/// kept, so holding thousands of these holds no secret.
public struct SpyglassDocument: Sendable, Hashable {
    /// The masked tree. Never shown directly: its hidden values are tags that only ``SpyglassMask`` turns into text.
    let tree: JSONValue

    public init(object: JSONValue) { tree = SpyglassMask.mask(SpyglassNormalizer.base(object)) }

    /// A Helm release, compared by its chart and the values somebody chose.
    public init(release name: String, chart: String, version: String, appVersion: String?, values: JSONValue) {
        var out: [String: JSONValue] = ["kind": "HelmRelease", "name": .string(name), "chart": SpyglassMask.naming(chart), "version": SpyglassMask.naming(version),
                                        "values": SpyglassMask.maskValues(values)]
        if let appVersion { out["appVersion"] = SpyglassMask.naming(appVersion) }
        tree = .object(out)
    }

    /// Roughly what holding this costs, for the budget of one side.
    var byteCount: Int { Self.bytes(of: tree) }

    private static func bytes(of value: JSONValue) -> Int {
        switch value {
        case .object(let object): object.reduce(16) { $0 + $1.key.utf8.count + 16 + bytes(of: $1.value) }
        case .array(let items): items.reduce(16) { $0 + bytes(of: $1) }
        case .string(let s): 16 + s.utf8.count
        default: 16
        }
    }

    private var isSecret: Bool { tree["kind"]?.stringValue == "Secret" }

    public static func same(_ left: SpyglassDocument, _ right: SpyglassDocument, options: SpyglassOptions) -> Bool {
        SpyglassNormalizer.apply(options, to: left.tree) == SpyglassNormalizer.apply(options, to: right.tree)
    }

    /// The two YAML texts to diff. A side that does not have the object is empty.
    public static func yaml(_ left: SpyglassDocument?, _ right: SpyglassDocument?, options: SpyglassOptions) -> (left: String, right: String) {
        let l = left.map { SpyglassNormalizer.apply(options, to: $0.tree) }
        let r = right.map { SpyglassNormalizer.apply(options, to: $0.tree) }
        // Only the right side says "(different value)", so the two lines differ and the diff marks them.
        return (l.map { YAMLCodec.dump(SpyglassMask.render($0, against: nil)) } ?? "",
                r.map { YAMLCodec.dump(SpyglassMask.render($0, against: l)) } ?? "")
    }

    // MARK: Secrets

    public struct SecretKey: Sendable, Hashable, Identifiable {
        public enum State: String, Sendable { case same = "same value", different = "different value", onlyLeft = "only left", onlyRight = "only right", notCompared = "not compared" }
        public var name: String
        public var state: State
        public var id: String { name }
    }

    /// Key names and whether the values agree; nil when neither side is a Secret.
    public static func secretKeys(_ left: SpyglassDocument?, _ right: SpyglassDocument?, otherSideUnread: Bool = false) -> [SecretKey]? {
        guard left?.isSecret == true || right?.isSecret == true else { return nil }
        let l = left?.tree["data"]?.objectValue ?? [:], r = right?.tree["data"]?.objectValue ?? [:]
        return Set(l.keys).union(r.keys).sorted().map { key in
            let state: SecretKey.State = otherSideUnread && (left == nil || right == nil) ? .notCompared : l[key] == nil ? .onlyRight : r[key] == nil ? .onlyLeft : l[key] == r[key] ? .same : .different
            return SecretKey(name: key, state: state)
        }
    }

    // MARK: Workloads

    struct Container: Equatable {
        var image: String
        var env: [String: JSONValue]
        var envFrom: JSONValue?
        var resources: JSONValue?
        var probes: [JSONValue?]
    }

    struct Workload: Equatable {
        var replicas: Int?
        var names: [String]
        var containers: [String: Container]
    }

    private func workload(_ options: SpyglassOptions) -> Workload? {
        let v = SpyglassNormalizer.apply(options, to: tree)
        let path: String
        switch v["kind"]?.stringValue {
        case "Deployment", "StatefulSet", "DaemonSet": path = "spec.template.spec"
        case "CronJob": path = "spec.jobTemplate.spec.template.spec"
        default: return nil
        }
        let spec = v.value(at: path)
        var names: [String] = [], containers: [String: Container] = [:]
        for raw in (spec?["containers"]?.arrayValue ?? []) + (spec?["initContainers"]?.arrayValue ?? []) {
            guard let name = raw["name"]?.stringValue else { continue }
            var env: [String: JSONValue] = [:]
            for item in raw["env"]?.arrayValue ?? [] { if let key = item["name"]?.stringValue { env[key] = item } }
            names.append(name)
            containers[name] = Container(image: raw["image"]?.stringValue ?? "", env: env, envFrom: raw["envFrom"], resources: raw["resources"],
                                         probes: [raw["livenessProbe"], raw["readinessProbe"], raw["startupProbe"]])
        }
        let kind = v["kind"]?.stringValue
        let replicas = kind == "Deployment" || kind == "StatefulSet" ? v.value(at: "spec.replicas")?.intValue ?? 1 : nil
        return Workload(replicas: replicas, names: names, containers: containers)
    }

    /// The image without its repository path: `team/api:1.2` → `1.2`.
    static func tag(of image: String) -> String {
        let shown = SpyglassMask.renderText(image, against: nil)
        if let at = shown.firstIndex(of: "@") { return String(shown[shown.index(after: at)...].prefix(19)) }
        let last = shown.split(separator: "/").last.map(String.init) ?? shown
        guard let colon = last.lastIndex(of: ":") else { return "latest" }
        return String(last[last.index(after: colon)...])
    }

    private static func shown(_ text: String) -> String { SpyglassMask.renderText(text, against: nil) }

    private static func changedEnv(_ a: Container, _ b: Container) -> [String] {
        Set(a.env.keys).union(b.env.keys).filter { a.env[$0] != b.env[$0] }.sorted()
    }

    private static func requests(_ container: Container?, _ name: String) -> String {
        SpyglassMask.renderText(container?.resources?.value(at: "requests.\(name)")?.stringValue ?? "none", against: nil)
    }

    /// The short list "What differs". Empty when the two are equal.
    public static func differences(_ left: SpyglassDocument, _ right: SpyglassDocument, options: SpyglassOptions) -> [String] {
        guard !same(left, right, options: options) else { return [] }
        if let keys = secretKeys(left, right) {
            let changed = keys.filter { $0.state != .same }
            return changed.isEmpty ? ["Metadata or type"] : changed.map { "Key \($0.name): \($0.state.rawValue)" }
        }
        if left.tree["kind"]?.stringValue == "HelmRelease" {
            var out: [String] = []
            for (key, title) in [("chart", "Chart"), ("version", "Chart version"), ("appVersion", "App version"), ("values", "Values")]
            where left.tree[key] != right.tree[key] { out.append(title) }
            return out.isEmpty ? ["Other fields"] : out
        }
        var out: [String] = []
        if let a = left.workload(options), let b = right.workload(options) {
            if a.replicas != b.replicas { out.append("Replicas: \(a.replicas.map(String.init) ?? "–") → \(b.replicas.map(String.init) ?? "–")") }
            for name in a.names + b.names.filter({ a.containers[$0] == nil }) {
                let label = a.names.count > 1 || b.names.count > 1 ? " (\(Self.shown(name)))" : ""
                guard let x = a.containers[name], let y = b.containers[name] else {
                    out.append("Container \(Self.shown(name)): only \(a.containers[name] == nil ? "right" : "left")")
                    continue
                }
                if x.image != y.image {
                    let shown = SpyglassMask.renderText(x.image, against: nil), other = SpyglassMask.renderText(y.image, against: x.image)
                    out.append("Image\(label): \(shown) → \(other)")
                }
                let env = changedEnv(x, y)
                if !env.isEmpty { out.append("Environment\(label): \(env.map(Self.shown).joined(separator: ", "))") }
                if x.envFrom != y.envFrom { out.append("Environment sources\(label)") }
                if x.resources != y.resources { out.append("Resources\(label)") }
                if x.probes != y.probes { out.append("Probes\(label)") }
            }
        }
        return out.isEmpty ? ["Other fields"] : out
    }

    /// The summary column of the namespace table.
    public static func summary(_ left: SpyglassDocument?, _ right: SpyglassDocument?, options: SpyglassOptions) -> String {
        if let keys = secretKeys(left, right) {
            if left != nil, right != nil {
                return keys.filter { $0.state != .same }.map { "\($0.name): \($0.state.rawValue)" }.joined(separator: ", ")
            }
            return "Keys: " + keys.map(\.name).joined(separator: ", ")
        }
        if let release = (left ?? right), release.tree["kind"]?.stringValue == "HelmRelease" {
            func chart(_ d: SpyglassDocument) -> String { "\(Self.shown(d.tree["chart"]?.stringValue ?? ""))-\(Self.shown(d.tree["version"]?.stringValue ?? ""))" }
            guard let left, let right else { return chart(release) }
            var parts = [chart(left) == chart(right) ? chart(left) : "\(chart(left)) → \(chart(right))"]
            if left.tree["values"] != right.tree["values"] { parts.append("values differ") }
            return parts.joined(separator: " · ")
        }
        let a = left?.workload(options), b = right?.workload(options)
        guard let one = a ?? b else { return "" }
        func pair(_ x: String, _ y: String) -> String { x == y ? x : "\(x) → \(y)" }
        let other = b ?? one, first = a ?? one
        let name = one.names.first ?? ""
        let x = first.containers[name], y = other.containers[name]
        var parts = [pair(tag(of: x?.image ?? y?.image ?? ""), tag(of: y?.image ?? x?.image ?? ""))]
        if one.replicas != nil {
            parts.append("replicas " + pair(first.replicas.map(String.init) ?? "–", other.replicas.map(String.init) ?? "–"))
        }
        parts.append("cpu " + pair(requests(x ?? y, "cpu"), requests(y ?? x, "cpu")))
        parts.append("memory " + pair(requests(x ?? y, "memory"), requests(y ?? x, "memory")))
        if let x, let y {
            let env = changedEnv(x, y)
            if !env.isEmpty { parts.append("env " + env.map(Self.shown).joined(separator: ", ")) }
        }
        // The columns above describe the first container; say when another one differs too.
        let others = Set(first.names).union(other.names).subtracting([name]).filter { first.containers[$0] != other.containers[$0] }.sorted()
        if !others.isEmpty { parts.append("also differs: " + others.map(Self.shown).joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }
}
