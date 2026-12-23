import Foundation

/// Runs the upgrade checks of one cluster. Every check stands alone: a 403 or a missing API leaves the others running and is
/// reported as "not checked".
public enum UpgradeCheckLoader {
    static let objectCap = 5000
    static let releaseCap = 500
    static let webhookCap = 200
    /// The version skew policy: three minor versions, but two for kubelets older than 1.25.
    /// https://kubernetes.io/releases/version-skew-policy/
    static func kubeletSkewLimit(_ kubelet: MinorVersion) -> Int { kubelet < MinorVersion(1, 25) ? 2 : 3 }

    /// The workload kinds whose `last-applied-configuration` is looked at. Never Secrets.
    static let appliedKinds: [ResourceKind] = [.deployment, .statefulSet, .daemonSet, .cronJob, .ingress, .horizontalPodAutoscaler, .podDisruptionBudget]

    private struct Result: Sendable {
        var findings: [UpgradeFinding] = []
        var state: UpgradeCheckState = .done
    }

    /// Reasons collected while a check runs.
    private struct Notes {
        var parts: [String] = []
        var succeeded = false
        var state: UpgradeCheckState {
            if parts.isEmpty { return .done }
            let text = parts.joined(separator: " ")
            return succeeded ? .partial(text) : .notChecked(text)
        }
    }

    public static func load(client: any KubeClientProtocol, clusterID: ClusterID, target requested: MinorVersion? = nil,
                            cache: DecodedReleaseCache = .shared, now: Date = Date()) async -> UpgradeReport {
        let version = try? await client.version()
        let current = version.flatMap(MinorVersion.init(kubeVersion:))
        let target = requested ?? current?.next ?? KubeDeprecations.knownThrough
        var checks: [UpgradeCheckID: UpgradeCheckState] = [:]
        var findings: [UpgradeFinding] = []
        let gitVersion = version.map { String($0.gitVersion.prefix(80)) }
        if let current, target <= current {
            let reason = UpgradeCheckState.notChecked("The target \(target) is not newer than the cluster's \(current).")
            return UpgradeReport(clusterID: clusterID, current: current, gitVersion: gitVersion, target: target, findings: [],
                                 checks: Dictionary(uniqueKeysWithValues: UpgradeCheckID.allCases.map { ($0, reason) }), generatedAt: now)
        }
        func take(_ id: UpgradeCheckID, _ result: Result) {
            checks[id] = result.state
            findings += result.findings
        }
        take(.servedAPIs, await served(client, current: current, target: target))
        take(.helmReleases, await helm(client, clusterID: clusterID, target: target, cache: cache))
        take(.liveRequests, await live(client, target: target))
        let applied = await applied(client, target: target)
        take(.lastApplied, applied.result)
        take(.kubeletSkew, await kubelets(client, target: target))
        take(.disruption, disruption(budgets: applied.budgets, workloads: applied.workloads))
        take(.webhooks, await webhooks(client))
        return UpgradeReport(clusterID: clusterID, current: current, gitVersion: gitVersion, target: target,
                             findings: findings, checks: checks, generatedAt: now)
    }

    // MARK: (a) served versions

    private static func served(_ client: any KubeClientProtocol, current: MinorVersion?, target: MinorVersion) async -> Result {
        guard let current else { return Result(state: .notChecked("The cluster version could not be read.")) }
        do {
            guard let served = try await client.discovery().groupVersions else {
                return Result(state: .notChecked("The served versions are not available for this cluster."))
            }
            let removed = KubeDeprecations.table.filter { $0.removedIn > current && $0.removedIn <= target && served.contains($0.apiVersion) }
            let findings = Dictionary(grouping: removed, by: \.apiVersion).map { apiVersion, entries in
                UpgradeFinding(level: .information, check: .servedAPIs,
                               title: "Served now, removed in \(entries.map(\.removedIn).min() ?? target). Serving it does not mean anything uses it.",
                               object: "\(apiVersion) (\(entries.map(\.kind).sorted().joined(separator: ", ")))",
                               replacement: entries.compactMap(\.replacement).first, action: "Check the other results for actual use.")
            }
            return Result(findings: findings)
        } catch {
            return Result(state: .notChecked(DrydockReading.reason(error)))
        }
    }

    // MARK: (b) Helm releases

    private static func helm(_ client: any KubeClientProtocol, clusterID: ClusterID, target: MinorVersion, cache: DecodedReleaseCache) async -> Result {
        let listing: HelmReleaseListing
        do { listing = try await HelmReleaseCatalog.load(client: client, namespace: nil) } catch {
            return Result(state: .notChecked(DrydockReading.reason(error)))
        }
        if listing.failure != nil { return Result(state: .notChecked("Not permitted to list the release records.")) }
        var notes = Notes()
        notes.succeeded = true
        // ConfigMap storage was used because Secrets gave nothing: find out whether that is because they may not be listed.
        if listing.storage == .configMap {
            do { _ = try await client.listMetadata(kind: .secret, namespace: nil, labelSelector: HelmReleaseCatalog.labelSelector, limit: 1) } catch {
                notes.parts.append("Releases stored in Secrets could not be listed.")
            }
        }
        // An empty answer from Secrets says nothing about ConfigMap storage that may not be listed.
        if listing.releases.isEmpty {
            do { _ = try await client.listMetadata(kind: .configMap, namespace: nil, labelSelector: HelmReleaseCatalog.labelSelector, limit: 1) } catch {
                notes.parts.append("Releases stored in ConfigMaps could not be listed.")
            }
        }
        var releases = listing.releases.filter { $0.current.status != .uninstalled }
        if releases.count > releaseCap {
            notes.parts.append("Only the first \(releaseCap) of \(releases.count) releases were read.")
            releases = Array(releases.prefix(releaseCap))
        }
        let reader = HelmReleaseReader(client: client, cluster: clusterID, cache: cache)
        let decoded = await DrydockReading.bounded(releases) { release -> (findings: [UpgradeFinding], unreadable: Bool) in
            guard let record = try? await reader.read(release.current) else { return ([], true) }
            return manifestFindings(record.manifest, release: release, target: target)
        }
        let unreadable = decoded.filter(\.unreadable).count
        if unreadable > 0 { notes.parts.append("\(unreadable) release\(unreadable == 1 ? "" : "s") could not be read completely.") }
        if !releases.isEmpty, unreadable == releases.count { notes.succeeded = false }
        return Result(findings: decoded.flatMap(\.findings), state: notes.state)
    }

    static func manifestFindings(_ manifest: String, release: HelmReleaseSummary, target: MinorVersion) -> (findings: [UpgradeFinding], unreadable: Bool) {
        var findings: [UpgradeFinding] = []
        var unreadable = false
        for document in YAMLCodec.parseDocuments(manifest) {
            if document.diagnostic != nil { unreadable = true; continue }
            guard let value = document.value else { continue }
            let objects = value["kind"]?.stringValue == "List" ? (value["items"]?.arrayValue ?? []) : [value]
            for object in objects {
                guard let apiVersion = object["apiVersion"]?.stringValue, let kind = object["kind"]?.stringValue,
                      let entry = KubeDeprecations.entry(apiVersion: apiVersion, kind: kind), entry.removedIn <= target else { continue }
                let name = object.value(at: "metadata.name")?.stringValue ?? "?"
                let namespace = object.value(at: "metadata.namespace")?.stringValue ?? release.namespace
                findings.append(UpgradeFinding(
                    level: .blocks, check: .helmReleases, title: "Uses \(apiVersion), removed in \(entry.removedIn). The release cannot be upgraded afterwards.",
                    object: "Release \(release.namespace)/\(release.name), \(kind) \(namespace)/\(name)", replacement: entry.replacement,
                    action: "Upgrade the release to a chart that uses the new version before upgrading the cluster."))
            }
        }
        return (findings, unreadable)
    }

    // MARK: (c) live requests

    private static func live(_ client: any KubeClientProtocol, target: MinorVersion) async -> Result {
        do {
            // The live client has its own deadline for the body; this one also covers an answer that never starts.
            let parsed = DeprecatedAPIRequest.parse(try await DrydockReading.withDeadline(.seconds(25)) { try await client.telemetry(.deprecatedAPIRequests) })
            let findings = parsed.requests.map { r -> UpgradeFinding in
                let breaks = r.removedRelease.map { $0 <= target } ?? false
                let name = r.subresource.isEmpty ? r.resource : "\(r.resource)/\(r.subresource)"
                let replacement = KubeDeprecations.table.first { $0.apiVersion == r.apiVersion && HelmManifest.pluralGuess($0.kind) == r.resource }?.replacement
                return UpgradeFinding(
                    level: breaks ? .fixFirst : .information, check: .liveRequests,
                    title: r.removedRelease.map { "A client has called this API, which is removed in \($0)." } ?? "A client has called this deprecated API.",
                    object: "\(r.apiVersion) \(name)", replacement: replacement,
                    action: "Find the client in the API server's audit log or warnings and update it. The count covers one API server since it started.")
            }
            var parts: [String] = []
            if parsed.truncated { parts.append("The metrics were too large or too slow to read completely.") }
            if parsed.unreadable > 0 { parts.append("\(parsed.unreadable) sample\(parsed.unreadable == 1 ? "" : "s") could not be read.") }
            return Result(findings: findings, state: parts.isEmpty ? .done : .partial(parts.joined(separator: " ")))
        } catch {
            return Result(state: .notChecked(DrydockReading.reason(error)))
        }
    }

    // MARK: (d) last-applied annotations

    private struct Workload: Sendable {
        var kind: String
        var namespace: String
        var name: String
        var replicas: Int?
        var appliedVersion: String?
    }

    private struct Budget: Sendable {
        var namespace: String
        var name: String
        var disruptionsAllowed: Int?
        var expectedPods: Int?
    }

    private struct Applied {
        var result: Result
        var budgets: (items: [Budget], problem: String?)
        var workloads: (items: [Workload], problem: String?)
    }

    /// The `apiVersion` of an applied manifest, if it names the same kind. The annotation itself goes no further.
    static func appliedVersion(_ object: JSONValue, kind: String) -> String? {
        guard let text = object.value(at: "metadata.annotations")?["kubectl.kubernetes.io/last-applied-configuration"]?.stringValue,
              text.utf8.count <= 1_048_576, let json = try? JSONValue.parse(Data(text.utf8)), json["kind"]?.stringValue == kind else { return nil }
        return json["apiVersion"]?.stringValue.map { String($0.prefix(100)) }
    }

    private static func applied(_ client: any KubeClientProtocol, target: MinorVersion) async -> Applied {
        var notes = Notes()
        var findings: [UpgradeFinding] = []
        var budgets: [Budget] = []
        var workloads: [Workload] = []
        var budgetProblem: String?
        var workloadProblems: [String] = []
        for kind in appliedKinds {
            do {
                let page = try await DrydockReading.pages(kind, client: client, cap: objectCap) { object -> (Workload, Budget?) in
                    let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
                    let name = object.value(at: "metadata.name")?.stringValue ?? "?"
                    let workload = Workload(kind: kind.kind, namespace: namespace, name: name, replicas: object.value(at: "spec.replicas")?.intValue,
                                            appliedVersion: appliedVersion(object, kind: kind.kind))
                    let budget = kind == .podDisruptionBudget ? Budget(namespace: namespace, name: name,
                                                                       disruptionsAllowed: object.value(at: "status.disruptionsAllowed")?.intValue,
                                                                       expectedPods: object.value(at: "status.expectedPods")?.intValue) : nil
                    return (workload, budget)
                }
                notes.succeeded = true
                if page.truncated {
                    let text = "Only the first \(objectCap) \(kind.plural) were read."
                    notes.parts.append(text)
                    if kind == .podDisruptionBudget { budgetProblem = text } else { workloadProblems.append(text) }
                }
                budgets += page.items.compactMap(\.1)
                workloads += page.items.map(\.0)
            } catch {
                let text = "\(kind.plural) were not read. \(DrydockReading.reason(error))"
                notes.parts.append(text)
                if kind == .podDisruptionBudget { budgetProblem = text } else if kind == .deployment || kind == .statefulSet { workloadProblems.append(text) }
            }
        }
        for w in workloads {
            guard let applied = w.appliedVersion, let entry = KubeDeprecations.entry(apiVersion: applied, kind: w.kind), entry.removedIn <= target else { continue }
            findings.append(UpgradeFinding(level: .fixFirst, check: .lastApplied,
                                           title: "Last applied with \(applied), removed in \(entry.removedIn).",
                                           object: "\(w.kind) \(w.namespace)/\(w.name)", replacement: entry.replacement,
                                           action: "Update the manifest that applies this object."))
        }
        return Applied(result: Result(findings: findings, state: notes.state),
                       budgets: (budgets, budgetProblem),
                       workloads: (workloads, workloadProblems.isEmpty ? nil : workloadProblems.joined(separator: " ")))
    }

    // MARK: (e) kubelet skew

    private static func kubelets(_ client: any KubeClientProtocol, target: MinorVersion) async -> Result {
        do {
            let page = try await DrydockReading.pages(.node, client: client, cap: objectCap) { object -> (name: String, version: String) in
                (object.value(at: "metadata.name")?.stringValue ?? "?", String((object.value(at: "status.nodeInfo.kubeletVersion")?.stringValue ?? "").prefix(80)))
            }
            var findings: [UpgradeFinding] = []
            var unknown = 0
            for node in page.items {
                guard let kubelet = MinorVersion(node.version), kubelet.major == target.major else { unknown += 1; continue }
                let limit = kubeletSkewLimit(kubelet)
                if target.minor - kubelet.minor > limit {
                    findings.append(UpgradeFinding(level: .blocks, check: .kubeletSkew,
                                                   title: "Its kubelet is \(kubelet), more than \(limit) minor versions behind \(target).",
                                                   object: "Node \(node.name)", action: "Upgrade the node first."))
                }
            }
            var parts: [String] = []
            if unknown > 0 { parts.append("\(unknown) node version\(unknown == 1 ? "" : "s") could not be read.") }
            if page.truncated { parts.append("Only the first \(objectCap) nodes were read.") }
            if page.items.isEmpty { return Result(state: .notChecked("No nodes were listed.")) }
            return Result(findings: findings, state: parts.isEmpty ? .done : .partial(parts.joined(separator: " ")))
        } catch {
            return Result(state: .notChecked(DrydockReading.reason(error)))
        }
    }

    // MARK: (f) disruption budgets and single replicas

    private static func disruption(budgets: (items: [Budget], problem: String?), workloads: (items: [Workload], problem: String?)) -> Result {
        var findings: [UpgradeFinding] = []
        var unreported = 0
        for b in budgets.items {
            guard let allowed = b.disruptionsAllowed else { unreported += 1; continue }
            // A budget that matches no pod allows nothing but holds nothing back either.
            if allowed == 0, (b.expectedPods ?? 1) > 0 {
                findings.append(UpgradeFinding(level: .fixFirst, check: .disruption, title: "Allows no disruption now, so a node drain would wait.",
                                               object: "PodDisruptionBudget \(b.namespace)/\(b.name)",
                                               action: "Add replicas or relax the budget before draining nodes."))
            }
        }
        let single = workloads.items.filter { ($0.kind == "Deployment" || $0.kind == "StatefulSet") && $0.replicas == 1 }
            .map { "\($0.kind) \($0.namespace)/\($0.name)" }.sorted()
        if !single.isEmpty {
            let shown = single.prefix(20).joined(separator: ", ") + (single.count > 20 ? " and \(single.count - 20) more" : "")
            findings.append(UpgradeFinding(level: .information, check: .disruption, title: "One replica only: it is unavailable while its node drains.",
                                           object: shown, action: "Add a replica if that matters."))
        }
        var parts = [budgets.problem, workloads.problem].compactMap { $0 }
        if unreported > 0 { parts.append("\(unreported) budget\(unreported == 1 ? "" : "s") had no status.") }
        return Result(findings: findings, state: parts.isEmpty ? .done : .partial(parts.joined(separator: " ")))
    }

    // MARK: (g) webhooks

    private struct Hook: Sendable {
        var configuration: String
        var name: String
        var namespace: String
        var service: String
    }

    private enum ServiceHealth: Sendable { case ready, missing, noEndpoints, unknown(String) }

    private static func webhooks(_ client: any KubeClientProtocol) async -> Result {
        var notes = Notes()
        var hooks: [Hook] = []
        for kind in [ResourceKind.validatingWebhookConfiguration, .mutatingWebhookConfiguration] {
            do {
                let page = try await DrydockReading.pages(kind, client: client, cap: objectCap) { object -> [Hook] in
                    let configuration = "\(kind.kind) \(object.value(at: "metadata.name")?.stringValue ?? "?")"
                    return (object["webhooks"]?.arrayValue ?? []).compactMap { hook in
                        // `Fail` is the default of admissionregistration.k8s.io/v1. URL webhooks have no Service to look at.
                        guard (hook["failurePolicy"]?.stringValue ?? "Fail") == "Fail",
                              let namespace = hook.value(at: "clientConfig.service.namespace")?.stringValue,
                              let service = hook.value(at: "clientConfig.service.name")?.stringValue else { return nil }
                        return Hook(configuration: configuration, name: hook["name"]?.stringValue ?? "?", namespace: namespace, service: service)
                    }
                }
                notes.succeeded = true
                if page.truncated { notes.parts.append("Only part of the \(kind.plural) were read.") }
                hooks += page.items.flatMap { $0 }
            } catch {
                notes.parts.append("\(kind.plural) were not read. \(DrydockReading.reason(error))")
            }
        }
        var services = Array(Set(hooks.map { "\($0.namespace)/\($0.service)" })).sorted()
        if services.count > webhookCap {
            notes.parts.append("Only \(webhookCap) webhook services were checked.")
            services = Array(services.prefix(webhookCap))
        }
        let states = await DrydockReading.bounded(services) { key -> (String, ServiceHealth) in (key, await health(of: key, client: client)) }
        let health = Dictionary(states, uniquingKeysWith: { a, _ in a })
        var findings: [UpgradeFinding] = []
        var unread: Set<String> = []
        for hook in hooks {
            let key = "\(hook.namespace)/\(hook.service)"
            let problem: String
            switch health[key] {
            case .missing: problem = "its Service \(key) does not exist"
            case .noEndpoints: problem = "its Service \(key) has no ready endpoints"
            case .unknown(let reason): unread.insert("Service \(key) could not be read. \(reason)"); continue
            case .ready, nil: continue
            }
            findings.append(UpgradeFinding(level: .fixFirst, check: .webhooks,
                                           title: "Webhook \(hook.name) fails closed and \(problem), so matching requests are rejected.",
                                           object: hook.configuration, action: "Restore the webhook's pods, or remove the configuration if it is left over."))
        }
        notes.parts += unread.sorted().prefix(5)
        return Result(findings: findings, state: notes.state)
    }

    private static func health(of key: String, client: any KubeClientProtocol) async -> ServiceHealth {
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return .unknown("The service reference is not valid.") }
        do {
            _ = try await client.getRaw(.service, name: parts[1], namespace: parts[0])
        } catch KubeError.notFound {
            return .missing
        } catch { return .unknown(DrydockReading.reason(error)) }
        do {
            let slices = try await client.listRaw(.endpointSlice, namespace: parts[0], options: ListOptions(labelSelector: "kubernetes.io/service-name=\(parts[1])"))
            guard let items = slices["items"]?.arrayValue else { return .unknown("The answer could not be read.") }
            let ready = items.contains { slice in
                (slice["endpoints"]?.arrayValue ?? []).contains { $0.value(at: "conditions.ready")?.boolValue != false }
            }
            return ready ? .ready : .noEndpoints
        } catch { return .unknown(DrydockReading.reason(error)) }
    }
}
