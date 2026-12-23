import Foundation

/// One `volume[]` sample with a `pvcRef` from a kubelet's `/stats/summary`.
public struct VolumeSample: Sendable, Hashable {
    public var namespace: String
    public var claim: String
    public var usedBytes: Double
    public var capacityBytes: Double
    public var inodes: Double?
    public var inodesUsed: Double?
    public var time: Date?

    /// The claim samples of a summary. Anything that is not a sensible number is left out; a document without `pods` is an error.
    public static func parse(_ data: Data) throws -> [VolumeSample] {
        guard let json = try? JSONValue.parse(data), let pods = json["pods"]?.arrayValue else {
            throw KubeError.decoding("The node statistics could not be read.")
        }
        func number(_ v: JSONValue?) -> Double? {
            switch v {
            case .int(let i)? where i >= 0: Double(i)
            case .double(let d)? where d >= 0 && d.isFinite: d
            default: nil
            }
        }
        return pods.flatMap { pod in
            (pod["volume"]?.arrayValue ?? []).compactMap { volume in
                guard let namespace = volume.value(at: "pvcRef.namespace")?.stringValue, let claim = volume.value(at: "pvcRef.name")?.stringValue,
                      let used = number(volume["usedBytes"]), let capacity = number(volume["capacityBytes"]), capacity > 0 else { return nil }
                return VolumeSample(namespace: namespace, claim: claim, usedBytes: used, capacityBytes: capacity, inodes: number(volume["inodes"]),
                                    inodesUsed: number(volume["inodesUsed"]), time: volume["time"]?.stringValue.flatMap { try? Date($0, strategy: .iso8601) })
            }
        }
    }
}

public enum VolumeLevel: Sendable, Equatable {
    case normal, warning, critical

    public static func of(fraction: Double) -> VolumeLevel { fraction >= 0.9 ? .critical : (fraction >= 0.8 ? .warning : .normal) }
    public var title: String {
        switch self {
        case .normal: "OK"
        case .warning: "Nearly full"
        case .critical: "Full"
        }
    }
}

public struct VolumeEntry: Sendable, Identifiable {
    public var namespace: String
    public var claim: String
    public var storageClass: String?
    public var requestedBytes: Double?
    public var pods: [String]
    public var sample: VolumeSample?
    /// Why there is no number.
    public var note: String?

    public var id: String { "\(namespace)/\(claim)" }
    public var fraction: Double? { sample.map { min($0.usedBytes / $0.capacityBytes, 1) } }
    public var percent: Int? { fraction.map { Int(($0 * 100).rounded(.down)) } }
    public var level: VolumeLevel { fraction.map(VolumeLevel.of(fraction:)) ?? .normal }
    /// Shown only when it is high: most file systems never come close.
    public var inodePercent: Int? {
        guard let total = sample?.inodes, total > 0, let used = sample?.inodesUsed else { return nil }
        let p = Int((min(used / total, 1) * 100).rounded(.down))
        return p > 80 ? p : nil
    }
    /// The volume lives on a file system shared with the node (hostPath, local-path), so the numbers are the whole disk's.
    public var isSharedDisk: Bool {
        guard let sample, let requestedBytes, requestedBytes > 0 else { return false }
        return sample.capacityBytes > requestedBytes * 1.5
    }
    public static let sharedDiskNote = "Shared disk: these numbers are the whole disk's, not this claim's"
}

public struct VolumeUsageReport: Sendable {
    public var clusterID: ClusterID
    public var entries: [VolumeEntry]
    public var limitations: [String]
    public var generatedAt: Date

    public init(clusterID: ClusterID, entries: [VolumeEntry], limitations: [String], generatedAt: Date) {
        self.clusterID = clusterID
        self.entries = entries.sorted {
            let a = $0.fraction ?? -1, b = $1.fraction ?? -1
            return a != b ? a > b : ($0.namespace, $0.claim) < ($1.namespace, $1.claim)
        }
        self.limitations = limitations
        self.generatedAt = generatedAt
    }
}

/// Reads volume usage from the kubelets of the nodes that run pods with claims. One read per node, only when asked.
public enum VolumeUsageLoader {
    static let claimCap = 5000
    static let podCap = 20000
    static let nodeCap = 200
    public static let nodeTimeout: Duration = .seconds(10)

    public static let notMounted = "Not mounted, so its use isn't known."
    /// hostPath provisioners, for one, do not appear in the kubelet's statistics at all.
    public static let notReported = "Mounted, but its storage driver doesn't report usage."

    private struct Mount: Sendable {
        var claim: String
        var pod: String
        var node: String?
    }

    /// The claims a pod mounts, its generic ephemeral volumes included. Finished pods hold no mount.
    private static func mounts(_ pod: JSONValue) -> [Mount] {
        let phase = pod.value(at: "status.phase")?.stringValue
        guard phase != "Succeeded", phase != "Failed", let name = pod.value(at: "metadata.name")?.stringValue else { return [] }
        let namespace = pod.value(at: "metadata.namespace")?.stringValue ?? ""
        let node = pod.value(at: "spec.nodeName")?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return (pod.value(at: "spec.volumes")?.arrayValue ?? []).compactMap { volume in
            var claim = volume.value(at: "persistentVolumeClaim.claimName")?.stringValue
            if claim == nil, volume["ephemeral"] != nil, let v = volume["name"]?.stringValue { claim = "\(name)-\(v)" }
            return claim.map { Mount(claim: "\(namespace)/\($0)", pod: name, node: node) }
        }
    }

    private static func entry(_ claim: JSONValue) -> VolumeEntry? {
        guard let name = claim.value(at: "metadata.name")?.stringValue else { return nil }
        return VolumeEntry(namespace: claim.value(at: "metadata.namespace")?.stringValue ?? "", claim: name,
                           storageClass: claim.value(at: "spec.storageClassName")?.stringValue,
                           requestedBytes: claim.value(at: "spec.resources.requests")?["storage"]?.stringValue.flatMap(Quantity.parse), pods: [])
    }

    private static func samples(of node: String, client: any KubeClientProtocol, timeout: Duration) async -> Result<[VolumeSample], KubeError> {
        do {
            let data = try await DrydockReading.withDeadline(timeout) { try await client.telemetry(.nodeStatsSummary(node: node)) }
            return .success(try VolumeSample.parse(data))
        } catch {
            return .failure(error as? KubeError ?? .cancelled)
        }
    }

    /// The newest sample of each claim wins (a shared claim is mounted on several nodes).
    static func newest(_ samples: [VolumeSample]) -> [String: VolumeSample] {
        Dictionary(samples.map { ("\($0.namespace)/\($0.claim)", $0) }) { a, b in (b.time ?? .distantPast) > (a.time ?? .distantPast) ? b : a }
    }

    public static func load(client: any KubeClientProtocol, clusterID: ClusterID, timeout: Duration = nodeTimeout,
                            now: Date = Date()) async -> VolumeUsageReport {
        var limitations: [String] = []
        var claims: [VolumeEntry] = []
        do {
            let page = try await DrydockReading.pages(.persistentVolumeClaim, client: client, cap: claimCap, keep: entry)
            claims = page.items
            if page.truncated { limitations.append("Only the first \(claimCap) claims were read.") }
        } catch {
            return VolumeUsageReport(clusterID: clusterID, entries: [], limitations: ["Claims not checked. \(DrydockReading.reason(error))"], generatedAt: now)
        }
        var mounted: [String: [Mount]] = [:]
        var podsKnown = false
        do {
            let page = try await DrydockReading.pages(.pod, client: client, cap: podCap, keep: mounts)
            mounted = Dictionary(grouping: page.items.flatMap { $0 }, by: \.claim)
            if page.truncated { limitations.append("Only the first \(podCap) pods were read.") } else { podsKnown = true }
        } catch { limitations.append("Pods not checked, so no usage could be read. \(DrydockReading.reason(error))") }

        var nodes = Set(claims.flatMap { mounted[$0.id] ?? [] }.compactMap(\.node)).sorted()
        var skipped: Set<String> = []
        if nodes.count > nodeCap {
            limitations.append("Only \(nodeCap) of \(nodes.count) nodes were read.")
            skipped = Set(nodes.dropFirst(nodeCap))
            nodes = Array(nodes.prefix(nodeCap))
        }
        let results = await DrydockReading.bounded(nodes) { node in (node, await samples(of: node, client: client, timeout: timeout)) }
        var all: [VolumeSample] = []
        var failed: Set<String> = skipped
        for (node, result) in results {
            switch result {
            case .success(let s): all += s
            case .failure(let error):
                failed.insert(node)
                if limitations.count < 30 { limitations.append("Node \(node) not read. \(DrydockReading.reason(error))") }
            }
        }
        let byClaim = newest(all)
        for i in claims.indices {
            let mounts = mounted[claims[i].id] ?? []
            claims[i].pods = Array(Set(mounts.map(\.pod))).sorted()
            claims[i].sample = byClaim[claims[i].id]
            guard claims[i].sample == nil else { continue }
            if mounts.isEmpty {
                claims[i].note = podsKnown ? notMounted : "Not known: the pods could not be read."
            } else if mounts.contains(where: { $0.node.map(failed.contains) ?? false }) {
                claims[i].note = "Not known: its node could not be read."
            } else if mounts.allSatisfy({ $0.node == nil }) {
                claims[i].note = notMounted
            } else {
                claims[i].note = notReported
            }
        }
        return VolumeUsageReport(clusterID: clusterID, entries: claims, limitations: limitations, generatedAt: now)
    }

    /// One claim, for its detail view: its pods and the statistics of one node.
    public static func loadClaim(client: any KubeClientProtocol, namespace: String, claim: String, timeout: Duration = nodeTimeout) async -> VolumeEntry {
        var out = VolumeEntry(namespace: namespace, claim: claim, pods: [])
        do {
            if let read = entry(try await client.getRaw(.persistentVolumeClaim, name: claim, namespace: namespace)) { out = read }
            let page = try await DrydockReading.pages(.pod, client: client, namespace: namespace, cap: podCap, keep: mounts)
            let mine = page.items.flatMap { $0 }.filter { $0.claim == out.id }
            out.pods = Array(Set(mine.map(\.pod))).sorted()
            guard let node = mine.compactMap(\.node).sorted().first else {
                out.note = page.truncated ? "Not known: there are too many pods to search." : notMounted
                return out
            }
            out.sample = newest(try await samples(of: node, client: client, timeout: timeout).get())[out.id]
            if out.sample == nil { out.note = notReported }
        } catch {
            out.note = "Usage not read. \(DrydockReading.reason(error))"
        }
        return out
    }
}
