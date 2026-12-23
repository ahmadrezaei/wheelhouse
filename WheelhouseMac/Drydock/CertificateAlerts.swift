import Foundation
import SwiftUI
import UserNotifications
import WheelhouseDesktop
import WheelhouseKit
import WheelhouseUI

/// "Certificates about to expire": keeps the names and end dates of the last checks in Application Support and, when the alert
/// monitor ticks, looks at them at most once a day. Before it notifies it reads that one certificate again; nothing else is read
/// in the background.
@MainActor
final class CertificateAlerts {
    static let shared = CertificateAlerts()

    struct Note: Sendable, Equatable {
        var id: String
        var clusterID: ClusterID
        var title: String
        var body: String
    }

    private let file: URL
    private let deliver: @Sendable (Note) async -> Bool
    private let authorized: @Sendable () async -> Bool
    private(set) var looking: Task<Void, Never>?
    private var observer: (any NSObjectProtocol)?

    init(file: URL = AppPaths.current.root.appending(path: "certificate-dates.json"), deliver: @escaping @Sendable (Note) async -> Bool = CertificateAlerts.post,
         authorized: @escaping @Sendable () async -> Bool = CertificateAlerts.mayNotify) {
        self.file = file
        self.deliver = deliver
        self.authorized = authorized
        // A removed cluster's names leave the disk at once, whether the alert is on or not.
        observer = NotificationCenter.default.addObserver(forName: ClusterEvents.invalidated, object: nil, queue: .main) { [weak self] note in
            guard ClusterEvents.wasRemoved(note), let id = ClusterEvents.clusterID(from: note) else { return }
            MainActor.assumeIsolated { self?.forget(id) }
        }
    }

    private func forget(_ id: ClusterID) {
        var ledger = ledger
        guard ledger.clusters.removeValue(forKey: id) != nil else { return }
        try? ledger.save(to: file)
    }

    var ledger: CertificateLedger { CertificateLedger.load(from: file) }

    func record(_ report: CertificateReport) {
        var ledger = ledger
        ledger.record(report)
        try? ledger.save(to: file)
    }

    static var isOn: Bool { AppGroup.defaults.object(forKey: AlertKeys.certificates) == nil || AppGroup.defaults.bool(forKey: AlertKeys.certificates) }

    /// Called by the alert monitor's and Crow's Nest's ticks. Cheap when there is nothing saved.
    func consider(registry: ClusterRegistry, settings: AlertSettings = AlertSettings.load(), on: Bool = CertificateAlerts.isOn, now: Date = Date()) {
        guard looking == nil, on, settings.enabled, !settings.isQuiet(at: now), !registry.isDemoMode else { return }
        let before = ledger
        if before.clusters.isEmpty { return }
        if let last = before.lastLooked, last <= now, now.timeIntervalSince(last) < CertificateWatch.interval { return }
        let wanted = Set(registry.clusters.filter { !$0.isDemo && settings.isEnabled(clusterID: $0.id) }.map(\.id))
        let names = Dictionary(registry.clusters.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let hide = settings.hideDetails
        let deliver = deliver, authorized = authorized
        looking = Task { [weak self] in
            // Without permission to notify there is no reason to read a Secret.
            guard await authorized() else { self?.looking = nil; return }
            let after = await CertificateWatch.look(before, clusters: wanted, now: now, reread: { cluster, item in
                guard let client = await MainActor.run(body: { registry.session(for: cluster).flatMap { $0.credentialsMissing ? nil : $0.client } }) else { return .unavailable }
                return await CertificateLoader.reread(client: client, source: item.source, namespace: item.namespace, name: item.name)
            }, deliver: { due in
                await deliver(Self.note(due, clusterName: names[due.cluster] ?? due.cluster, hide: hide, now: now))
            })
            // In Demo mode the registry lists the sample fleet only, which says nothing about removed clusters.
            self?.merge(after, from: before, known: registry.isDemoMode ? nil : Set(registry.clusters.map(\.id)))
            self?.looking = nil
        }
    }

    /// A check made while the look was running is newer than what the look worked on.
    func merge(_ after: CertificateLedger, from before: CertificateLedger, known: Set<ClusterID>?) {
        var current = ledger
        current.lastLooked = after.lastLooked
        for (id, cluster) in after.clusters {
            guard let now = current.clusters[id] else { continue }   // removed meanwhile
            if now.checkedAt == before.clusters[id]?.checkedAt {
                current.clusters[id] = cluster
            } else {
                // The newer check keeps its items; what was notified during the look stays marked.
                for (index, item) in now.items.enumerated() {
                    guard let told = cluster.items.first(where: { $0.source == item.source && $0.namespace == item.namespace && $0.name == item.name }),
                          told.notAfter == item.notAfter, let notified = told.notified else { continue }
                    current.clusters[id]?.items[index].notified = min(notified, item.notified ?? notified)
                }
            }
        }
        // Names of a removed cluster do not stay on disk.
        if let known { current.clusters = current.clusters.filter { known.contains($0.key) } }
        try? current.save(to: file)
    }

    nonisolated static func note(_ due: CertificateWatch.Due, clusterName: String, hide: Bool, now: Date) -> Note {
        let item = due.item
        let date = item.notAfter.formatted(date: .abbreviated, time: .omitted)
        let name = item.namespace.isEmpty ? item.name : "\(item.namespace)/\(item.name)"
        let ended = item.notAfter <= now
        return Note(id: "cert|\(due.cluster)|\(item.source.rawValue)|\(item.namespace)|\(item.name)|\(due.threshold)", clusterID: due.cluster,
                    title: hide ? clusterName : "\(clusterName) · Certificate \(ended ? "has ended" : "ends soon")",
                    body: hide ? "A certificate in a cluster needs attention." : "\(name) (\(item.source.title)) \(ended ? "ended" : "ends") on \(date).")
    }

    nonisolated static func mayNotify() async -> Bool {
        AlertNotifier.isAuthorized(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    nonisolated static func post(_ note: Note) async -> Bool {
        let center = UNUserNotificationCenter.current()
        guard await mayNotify() else { return false }
        let content = UNMutableNotificationContent()
        content.title = note.title
        content.body = note.body
        content.threadIdentifier = note.clusterID
        content.categoryIdentifier = await AlertNotifier.categoryIdentifier
        content.sound = .default
        var url = URLComponents()
        url.scheme = DeepLink.scheme
        url.host = "cluster"
        url.path = "/\(note.clusterID)"
        if let url = url.url { content.userInfo = ["url": url.absoluteString] }
        return (try? await center.add(UNNotificationRequest(identifier: note.id, content: content, trigger: nil))) != nil
    }
}

/// The row in Settings → Notifications.
struct CertificateAlertToggle: View {
    @AppStorage(AlertKeys.certificates, store: AppGroup.defaults) private var on = true

    var body: some View {
        Toggle("Certificates about to expire", isOn: $on)
            .help("Notifies 14, 7 and 1 days before a certificate ends, for clusters checked in Drydock → Certificates.")
    }
}

/// The soonest-ending certificates of the last checks, in the Crow's Nest panel. It reads the saved dates only.
struct CrowsNestCertificates: View {
    let registry: ClusterRegistry
    @State private var items: [(cluster: ClusterID, item: CertificateLedger.Item)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !items.isEmpty {
                Text("Certificates ending soon").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { _, entry in
                    let status = CertificateStatus.of(notAfter: entry.item.notAfter, now: Date())
                    HStack(spacing: 6) {
                        Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
                        Text("\(registry.config(for: entry.cluster)?.name ?? entry.cluster) · \(entry.item.name)").font(.caption).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(entry.item.notAfter.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(status.title)
                }
            }
        }
        .onAppear {
            items = registry.isDemoMode ? [] : CertificateAlerts.shared.ledger.soonest(limit: 3, now: Date(), clusters: Set(registry.clusters.map(\.id)))
        }
    }
}
