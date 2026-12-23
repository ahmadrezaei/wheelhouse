import Foundation
import Observation
import WheelhouseDesktop
import WheelhouseKit

/// The Drydock results of one cluster, kept in memory. Nothing is read until a section is shown or Refresh is pressed, and a run
/// whose view went away is cancelled and leaves the earlier result.
@MainActor @Observable
final class DrydockModel {
    private(set) var upgrade: UpgradeReport?
    private(set) var certificates: CertificateReport?
    private(set) var volumes: VolumeUsageReport?
    private(set) var running: Set<DrydockSection> = []
    /// The chosen upgrade target; nil is the next minor version.
    var target: MinorVersion?

    @ObservationIgnored private let session: ClusterSession
    @ObservationIgnored private var runs: [DrydockSection: Int] = [:]
    @ObservationIgnored private let watch: CertificateAlerts

    init(session: ClusterSession, watch: CertificateAlerts = .shared) {
        self.session = session
        self.watch = watch
    }

    func checkedAt(_ section: DrydockSection) -> Date? {
        switch section {
        case .upgrade: upgrade?.generatedAt
        case .certificates: certificates?.generatedAt
        case .volumes: volumes?.generatedAt
        }
    }

    /// Whether showing this section has to read something.
    func needsRun(_ section: DrydockSection) -> Bool {
        if section == .upgrade, let target, upgrade?.target != target { return true }
        return checkedAt(section) == nil
    }

    func run(_ section: DrydockSection) async {
        guard !session.credentialsMissing else { return }
        let number = (runs[section] ?? 0) + 1
        runs[section] = number
        running.insert(section)
        defer { if runs[section] == number { running.remove(section) } }
        let client = session.client, id = session.config.id
        // A cancelled or overtaken run is partial: it is thrown away.
        var current: Bool { !Task.isCancelled && runs[section] == number }
        switch section {
        case .upgrade:
            var report = await UpgradeCheckLoader.load(client: client, clusterID: id, target: target)
            // The cluster was upgraded past the target that was chosen earlier: go back to its next minor.
            let outdated = target != nil && report.verdict == .targetNotNewer
            if current, outdated { report = await UpgradeCheckLoader.load(client: client, clusterID: id) }
            if current {
                upgrade = report
                // Only after the result: the view restarts its task when the target changes, which cancels this run.
                if outdated { target = nil }
            }
        case .certificates:
            let report = await CertificateLoader.load(client: client, clusterID: id)
            if current {
                certificates = report
                if !session.config.isDemo { watch.record(report) }
            }
        case .volumes:
            let report = await VolumeUsageLoader.load(client: client, clusterID: id)
            if current { volumes = report }
        }
    }
}

/// App-wide Drydock state: one model per cluster.
@MainActor
final class DrydockHub {
    static let shared = DrydockHub()
    private var models: [ClusterID: (session: ObjectIdentifier, model: DrydockModel)] = [:]
    private var observer: (any NSObjectProtocol)?

    init() {
        // A removed cluster's session and client are not kept alive by its model.
        observer = NotificationCenter.default.addObserver(forName: ClusterEvents.invalidated, object: nil, queue: .main) { [weak self] note in
            guard ClusterEvents.wasRemoved(note), let id = ClusterEvents.clusterID(from: note) else { return }
            MainActor.assumeIsolated { self?.models[id] = nil }
        }
    }

    func model(for session: ClusterSession) -> DrydockModel {
        // A rebuilt session (changed credentials or server) starts with no results of the old one.
        if let known = models[session.config.id], known.session == ObjectIdentifier(session) { return known.model }
        let model = DrydockModel(session: session)
        models[session.config.id] = (ObjectIdentifier(session), model)
        return model
    }
}
