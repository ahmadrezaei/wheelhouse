import Foundation

/// The `upgrade_check`, `certificate_expiry` and `volume_usage` tools.
///
/// Like ``SurveyToolboxProvider`` it gets finished reports from closures the app supplies, so it never touches a client. A report
/// is kept for a minute. The output names objects and dates only: no key, no Secret data and no annotation content is in a report.
public struct DrydockToolboxProvider: ToolboxExtensionProviding {
    public typealias Upgrade = @Sendable (ClusterConfig, MinorVersion?) async -> UpgradeReport?
    public typealias Certificates = @Sendable (ClusterConfig) async -> CertificateReport?
    public typealias Volumes = @Sendable (ClusterConfig) async -> VolumeUsageReport?

    static let itemLimit = 200

    private let upgrades: Kept<UpgradeReport>
    private let certificates: Kept<CertificateReport>
    private let volumes: Kept<VolumeUsageReport>
    private let upgrade: Upgrade
    private let certificate: Certificates
    private let volume: Volumes
    private let now: @Sendable () -> Date

    public init(upgrade: @escaping Upgrade, certificates: @escaping Certificates, volumes: @escaping Volumes,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.upgrade = upgrade
        self.certificate = certificates
        self.volume = volumes
        self.now = now
        upgrades = Kept()
        self.certificates = Kept()
        self.volumes = Kept()
    }

    public var tools: Set<ReadTool> { [.upgradeCheck, .certificateExpiry, .volumeUsage] }

    public func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue {
        let unavailable: JSONValue = ["error": "drydock_unavailable", "message": "The cluster could not be read."]
        let namespace = input["namespace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        switch tool {
        case .upgradeCheck:
            var target: MinorVersion?
            if let text = input["target_version"]?.stringValue, !text.isEmpty {
                guard let parsed = MinorVersion(text) else { throw KubeError.invalid(message: "target_version must look like 1.34.", causes: []) }
                target = parsed
            }
            let wanted = target, upgrade = upgrade
            guard let report = await upgrades.value("\(cluster.id)|\(wanted?.description ?? "")", { await upgrade(cluster, wanted) }) else { return unavailable }
            if report.verdict == .targetNotNewer {
                throw KubeError.invalid(message: "target_version must be newer than the cluster's \(report.current?.description ?? "version").", causes: [])
            }
            return Self.output(report)
        case .certificateExpiry:
            let certificate = certificate
            guard let report = await certificates.value(cluster.id, { await certificate(cluster) }) else { return unavailable }
            return Self.output(report, namespace: namespace, within: min(max(input["within_days"]?.intValue ?? 90, 1), 3650), now: now())
        case .volumeUsage:
            let volume = volume
            guard let report = await volumes.value(cluster.id, { await volume(cluster) }) else { return unavailable }
            return Self.output(report, namespace: namespace, minimum: min(max(input["min_percent"]?.intValue ?? 0, 0), 100))
        default:
            throw KubeError.unsupported("Unknown Drydock tool.")
        }
    }

    private static func text(_ s: String) -> JSONValue { .string(String(s.prefix(400))) }

    static func output(_ report: UpgradeReport) -> JSONValue {
        var out: JSONValue = [
            "cluster": .string(report.clusterID), "current": .string(report.current?.description ?? "unknown"), "target": .string(report.target.description),
            "result": .string(report.verdict.title), "removals_known_up_to": .string(KubeDeprecations.knownThrough.description),
            "removal_list_final": .bool(report.isFinal), "note": .string(report.tableNote + " " + UpgradeReport.liveRequestsScope),
            "not_checked": .array(report.gaps.map { ["check": .string($0.check.title), "reason": text($0.state.reason ?? "")] }),
        ]
        out["findings"] = .array(report.findings.prefix(itemLimit).map { f in
            var item: JSONValue = ["level": .string(f.level.title), "check": .string(f.check.title), "object": text(f.object), "problem": text(f.title),
                                   "action": text(f.action)]
            if let replacement = f.replacement { item["replacement"] = .string(replacement) }
            return item
        })
        if !report.announced.isEmpty {
            out["announced_removals"] = .array(report.announced.prefix(itemLimit).map {
                ["api_version": .string($0.apiVersion), "kind": .string($0.kind), "removed_in": .string($0.removedIn.description)]
            })
        }
        if report.findings.count > itemLimit { out["omitted"] = .int(report.findings.count - itemLimit) }
        return out
    }

    static func output(_ report: CertificateReport, namespace: String?, within: Int, now: Date) -> JSONValue {
        let until = now.addingTimeInterval(Double(within) * 86400)
        let inScope = report.entries.filter { namespace == nil || $0.namespace == namespace }
        let shown = inScope.filter { ($0.endsAt.map { $0 <= until } ?? true) || !$0.uncoveredHosts.isEmpty || !$0.unknownHosts.isEmpty }
            .sorted { ($0.endsAt ?? .distantFuture, $0.namespace, $0.name) < ($1.endsAt ?? .distantFuture, $1.namespace, $1.name) }
        var out: JSONValue = ["cluster": .string(report.clusterID), "within_days": .int(within), "checked": .int(inScope.count),
                              "not_checked": .array(report.limitations.map(text))]
        out["items"] = .array(shown.prefix(itemLimit).map { e in
            var item: JSONValue = ["source": .string(e.source.title), "name": text(e.name), "status": .string(e.status(now: now).title)]
            if !e.namespace.isEmpty { item["namespace"] = .string(e.namespace) }
            if let ends = e.endsAt {
                item["ends"] = .string(ends.formatted(.iso8601))
                item["days_left"] = .int(Int((ends.timeIntervalSince(now) / 86400).rounded(.down)))
            }
            if let info = e.info {
                item["dns_names"] = .array(info.dnsNames.prefix(10).map(text))
                item["issuer"] = text(info.issuer)
            }
            if let problem = e.problem { item["problem"] = text(problem) }
            if !e.usedBy.isEmpty { item["used_by"] = .array(e.usedBy.prefix(10).map { text($0.label) }) }
            if !e.uncoveredHosts.isEmpty { item["hosts_not_covered"] = .array(e.uncoveredHosts.prefix(10).map(text)) }
            if !e.unknownHosts.isEmpty { item["hosts_coverage_unknown"] = .array(e.unknownHosts.prefix(10).map(text)) }
            return item
        })
        if shown.count > itemLimit { out["omitted"] = .int(shown.count - itemLimit) }
        return out
    }

    static func output(_ report: VolumeUsageReport, namespace: String?, minimum: Int) -> JSONValue {
        let inScope = report.entries.filter { namespace == nil || $0.namespace == namespace }
        let shown = inScope.filter { ($0.percent ?? (minimum == 0 ? 100 : -1)) >= minimum }
        var out: JSONValue = ["cluster": .string(report.clusterID), "claims": .int(inScope.count),
                              "without_numbers": .int(inScope.filter { $0.sample == nil }.count), "not_checked": .array(report.limitations.map(text))]
        out["items"] = .array(shown.prefix(itemLimit).map { e in
            var item: JSONValue = ["namespace": .string(e.namespace), "claim": .string(e.claim), "pods": .array(e.pods.prefix(10).map(text))]
            if let storageClass = e.storageClass { item["storage_class"] = .string(storageClass) }
            if let sample = e.sample, let percent = e.percent {
                // For a shared disk the keys say so: these are not the claim's own numbers.
                let prefix = e.isSharedDisk ? "disk_" : ""
                item[prefix + "used_bytes"] = .int(Int(min(sample.usedBytes, 9e18)))
                item[prefix + "total_bytes"] = .int(Int(min(sample.capacityBytes, 9e18)))
                item[prefix + "percent"] = .int(percent)
                if let inodes = e.inodePercent { item["inode_percent"] = .int(inodes) }
                if e.isSharedDisk { item["note"] = .string(VolumeEntry.sharedDiskNote) }
            } else if let note = e.note {
                item["note"] = .string(note)
            }
            return item
        })
        if shown.count > itemLimit { out["omitted"] = .int(shown.count - itemLimit) }
        return out
    }

    /// One report per key, shared by calls that arrive while it is being made.
    private actor Kept<Report: Sendable> {
        private struct Entry { let made: ContinuousClock.Instant; let task: Task<Report?, Never> }
        private var entries: [String: Entry] = [:]

        func value(_ key: String, _ make: @escaping @Sendable () async -> Report?) async -> Report? {
            let now = ContinuousClock.now
            entries = entries.filter { now - $0.value.made < .seconds(60) }
            if let entry = entries[key] { return await entry.task.value }
            let task = Task { await make() }
            entries[key] = Entry(made: now, task: task)
            let report = await task.value
            if report == nil { entries[key] = nil }
            return report
        }
    }
}
