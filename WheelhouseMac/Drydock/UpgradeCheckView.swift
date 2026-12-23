import SwiftUI
import WheelhouseKit
import WheelhouseUI

struct UpgradeCheckView: View {
    let report: UpgradeReport
    let clusterName: String
    @Binding var target: MinorVersion?
    var running = false

    /// The chosen target is not the one the report was made for, so none of its results apply.
    static func isStale(_ report: UpgradeReport, target: MinorVersion?) -> Bool { target.map { $0 != report.target } ?? false }

    struct Row: Identifiable {
        var id: String
        var finding: UpgradeFinding
    }

    /// The rows of one section. A List needs identities that are unique across all its sections, not just within one.
    static func rows(_ report: UpgradeReport, level: UpgradeFindingLevel) -> [Row] {
        report.findings.filter { $0.level == level }.enumerated().map { Row(id: "\(level)/\($0.offset)", finding: $0.element) }
    }

    private var stale: Bool { Self.isStale(report, target: target) }

    var body: some View {
        List {
            Section { summary.listRowSeparator(.hidden) }
            if !stale { results }
            Section {
                Text(report.tableNote).font(.caption).foregroundStyle(.secondary)
                Text(UpgradeReport.liveRequestsScope).font(.caption).foregroundStyle(.secondary)
                if let url = URL(string: KubeDeprecations.sourceURL) { Link("Deprecated API Migration Guide", destination: url).font(.caption) }
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder private var results: some View {
            if !report.gaps.isEmpty {
                Section("Not checked") {
                    ForEach(report.gaps, id: \.check) { gap in
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(gap.check.title)
                                Text(gap.state.reason ?? "").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        } icon: { Image(systemName: "questionmark.circle").foregroundStyle(Palette.warning) }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            ForEach(UpgradeFindingLevel.allCases, id: \.self) { level in
                let findings = Self.rows(report, level: level)
                if !findings.isEmpty {
                    Section("\(level.title) (\(findings.count))") {
                        ForEach(findings) { row($0.finding) }
                    }
                }
            }
            if !report.announced.isEmpty {
                Section("Announced removals after \(KubeDeprecations.knownThrough.description)") {
                    ForEach(report.announced, id: \.self) { api in
                        Text("\(api.apiVersion) \(api.kind), removed in \(api.removedIn.description)")
                            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Image(systemName: stale ? "clock" : symbol).foregroundStyle(stale ? Palette.info : color).font(.title2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(stale ? "\(running ? "Checking" : "Not checked yet") for Kubernetes \(target?.description ?? "")" : report.verdict.title)
                    .font(.title3.weight(.semibold))
                Text("This cluster runs \(report.gitVersion ?? "an unknown version").").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let current = report.current {
                Picker("Target version", selection: Binding(get: { target ?? current.next }, set: { target = $0 })) {
                    ForEach(UpgradeReport.targets(current: current), id: \.self) { version in
                        Text(version > KubeDeprecations.knownThrough ? "\(version.description) (list not final)" : version.description).tag(version)
                    }
                }
                .fixedSize()
            }
            Button { Pasteboard.copy(report.markdown(clusterName: clusterName)) } label: { Label("Copy as Markdown", systemImage: "doc.on.doc") }
                .disabled(stale)
        }
        .padding(.vertical, Spacing.s)
    }

    private var symbol: String {
        switch report.verdict {
        case .ready: "checkmark.circle.fill"
        case .blocked: "xmark.octagon.fill"
        case .fixFirst: "exclamationmark.triangle.fill"
        case .incomplete, .notFinal, .targetNotNewer, .versionUnknown: "questionmark.circle.fill"
        }
    }

    private var color: Color {
        switch report.verdict {
        case .ready: Palette.healthy
        case .blocked: Palette.critical
        default: Palette.warning
        }
    }

    private func row(_ finding: UpgradeFinding) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(finding.object).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            Text(finding.title)
            if let replacement = finding.replacement { Text("Replacement: \(replacement)").font(.caption) }
            Text(finding.action).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
