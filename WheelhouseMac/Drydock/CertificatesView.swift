import SwiftUI
import WheelhouseKit
import WheelhouseUI

extension CertificateStatus {
    var symbol: String {
        switch self {
        case .expired: "xmark.octagon.fill"
        case .critical: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .unreadable: "questionmark.circle"
        case .good: "checkmark.circle"
        }
    }
    var color: Color {
        switch self {
        case .expired, .critical: Palette.critical
        case .warning, .unreadable: Palette.warning
        case .good: Palette.healthy
        }
    }
}

struct CertificatesView: View {
    let report: CertificateReport
    let namespace: String?
    @State private var selection: CertificateEntry.ID?

    private var entries: [CertificateEntry] {
        namespace.map { ns in report.entries.filter { $0.namespace == ns } } ?? report.entries
    }

    var body: some View {
        let now = Date()
        VStack(spacing: 0) {
            DrydockLimitations(lines: report.limitations)
            if entries.isEmpty {
                ContentUnavailableView(report.limitations.isEmpty ? "No certificates found" : "Nothing could be shown", systemImage: "checkmark.seal",
                                       description: Text(report.limitations.isEmpty ? "No TLS Secrets, Certificates or CA bundles were found." : "See what could not be read above."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(entries, selection: $selection) {
                    TableColumn("Status") { entry in
                        let status = entry.status(now: now)
                        HStack(spacing: 4) {
                            Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
                            Text(!entry.uncoveredHosts.isEmpty ? "\(status.title), host not covered"
                                 : entry.unknownHosts.isEmpty ? status.title : "\(status.title), can't tell if every host is covered")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .width(min: 150, ideal: 190)
                    TableColumn("Name") { Text($0.name).help($0.name) }.width(min: 120, ideal: 200)
                    TableColumn("Namespace") { Text($0.namespace.isEmpty ? "–" : $0.namespace) }.width(min: 80, ideal: 110)
                    TableColumn("Source") { Text($0.source.title) }.width(min: 90, ideal: 110)
                    TableColumn("Ends") { entry in Text(entry.endsAt?.formatted(date: .abbreviated, time: .omitted) ?? "–") }.width(min: 90, ideal: 110)
                    TableColumn("Names and use") { entry in
                        let text = entry.problem ?? (entry.info?.dnsNames.isEmpty == false ? entry.info?.dnsNames.joined(separator: ", ") : entry.info?.subject) ?? ""
                        Text(text).lineLimit(1).help(text)
                    }
                }
                if let entry = entries.first(where: { $0.id == selection }) {
                    Divider()
                    ScrollView { detail(entry).padding(Spacing.l).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 190)
                }
            }
        }
    }

    private func detail(_ entry: CertificateEntry) -> some View {
        var lines: [(String, String)] = []
        if let info = entry.info {
            lines.append(("Subject", info.subject))
            if !info.dnsNames.isEmpty { lines.append(("DNS names", info.dnsNames.joined(separator: ", "))) }
            if !info.issuer.isEmpty { lines.append(("Issuer", info.selfSigned ? "\(info.issuer) (self-signed)" : info.issuer)) }
            if info.notBefore != .distantPast { lines.append(("Not before", info.notBefore.formatted())) }
            lines.append(("Not after", info.notAfter.formatted()))
            if !info.serial.isEmpty { lines.append(("Serial", info.serial)) }
        }
        if let other = entry.intermediate { lines.append(("Earlier in the chain", "\(other.subject), ends \(other.notAfter.formatted())")) }
        if !entry.usedBy.isEmpty { lines.append(("Used by", entry.usedBy.map(\.label).joined(separator: ", "))) }
        if !entry.uncoveredHosts.isEmpty { lines.append(("Host not covered", entry.uncoveredHosts.joined(separator: ", "))) }
        if !entry.unknownHosts.isEmpty { lines.append(("Can't tell if covered", entry.unknownHosts.joined(separator: ", "))) }
        if let problem = entry.problem { lines.append(("Problem", problem)) }
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.l, verticalSpacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                GridRow {
                    Text(line.0).foregroundStyle(.secondary)
                    Text(line.1).textSelection(.enabled)
                }
            }
        }
        .font(.callout)
    }
}
