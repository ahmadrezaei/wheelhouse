import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// `WorkspaceDestination.drydock(scope)`.
struct DrydockRootView: View {
    let scope: DrydockScope
    @Environment(ClusterRegistry.self) private var registry: ClusterRegistry?

    /// Includes the session: a view kept across a rebuilt one would go on reading the old server.
    static func identity(registry: ClusterRegistry?, scope: DrydockScope) -> String {
        "\(registry?.screenKey(for: scope.clusterID) ?? scope.clusterID)|\(scope.section.rawValue)|\(scope.namespace ?? "")"
    }

    var body: some View {
        if let session = registry?.session(for: scope.clusterID) {
            DrydockView(session: session, scope: scope).id(Self.identity(registry: registry, scope: scope))
        } else {
            ContentUnavailableView("Cluster not found", systemImage: "questionmark.folder", description: Text("This cluster is no longer in your list."))
        }
    }
}

struct DrydockView: View {
    let session: ClusterSession
    let namespace: String?
    @State private var section: DrydockSection
    @State private var model: DrydockModel
    /// Raised by Refresh: the section is read again even though it has a result.
    @State private var refreshes = 0
    @State private var handledRefreshes = 0

    init(session: ClusterSession, scope: DrydockScope) {
        self.session = session
        namespace = scope.namespace
        _section = State(initialValue: scope.section)
        _model = State(initialValue: DrydockHub.shared.model(for: session))
    }

    private struct RunKey: Hashable {
        var section: DrydockSection
        var target: MinorVersion?
        var refreshes: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if session.credentialsMissing {
                ContentUnavailableView("No credentials on this Mac", systemImage: "key.slash", description: Text("Add credentials to read this cluster."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.groupedBackground)
        // Cancelled when the view goes away or the section changes.
        .task(id: RunKey(section: section, target: model.target, refreshes: refreshes)) {
            let forced = refreshes != handledRefreshes
            handledRefreshes = refreshes
            if forced || model.needsRun(section) { await model.run(section) }
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.m) {
            Text("Drydock · \(session.config.name)").font(.headline)
            EnvBadge(session.config.environment)
            Picker("Section", selection: $section) {
                Text("Upgrade Check").tag(DrydockSection.upgrade)
                Text("Certificates").tag(DrydockSection.certificates)
                Text("Volume Usage").tag(DrydockSection.volumes)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 380)
            Spacer()
            if model.running.contains(section) { ProgressView().controlSize(.small).accessibilityLabel("Checking") }
            if let at = model.checkedAt(section) {
                TimelineView(.everyMinute) { _ in
                    Text("Checked \(at.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Button { refreshes += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(model.running.contains(section) || session.credentialsMissing)
                .help("Read the cluster again")
        }
        .padding(.horizontal, Spacing.l).padding(.vertical, Spacing.s)
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .upgrade:
            if let report = model.upgrade {
                UpgradeCheckView(report: report, clusterName: session.config.name, target: $model.target, running: model.running.contains(.upgrade))
            }
            else { waiting("Reading releases, manifests and nodes…") }
        case .certificates:
            if let report = model.certificates { CertificatesView(report: report, namespace: namespace) }
            else { waiting("Reading certificates…") }
        case .volumes:
            if let report = model.volumes { VolumeUsageView(report: report, namespace: namespace) }
            else { waiting("Asking the nodes for volume usage…") }
        }
    }

    @ViewBuilder private func waiting(_ text: String) -> some View {
        if model.running.contains(section) { ProgressView(text) }
        else { ContentUnavailableView("Not checked yet", systemImage: "arrow.clockwise", description: Text("Press Refresh to check.")) }
    }
}

/// What could not be read, above the results it makes incomplete.
struct DrydockLimitations: View {
    let lines: [String]

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Label("This list may be incomplete.", systemImage: "exclamationmark.triangle").font(.callout.weight(.medium))
                ForEach(Array(lines.prefix(6).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(line)
                }
                if lines.count > 6 { Text("and \(lines.count - 6) more").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, Spacing.l).padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.warning.opacity(0.12))
            .accessibilityElement(children: .combine)
        }
    }
}
