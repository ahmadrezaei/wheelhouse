import SwiftUI
import WheelhouseKit
import WheelhouseUI

extension VolumeLevel {
    var color: Color {
        switch self {
        case .normal: Palette.info
        case .warning: Palette.warning
        case .critical: Palette.critical
        }
    }
}

/// Used of total as a bar, with the percent and, when it is high, the level in words.
struct VolumeUsageBar: View {
    let entry: VolumeEntry

    var body: some View {
        if let fraction = entry.fraction, let percent = entry.percent {
            HStack(spacing: 6) {
                ProgressView(value: fraction).tint(entry.level.color).frame(minWidth: 60, maxWidth: 140).accessibilityHidden(true)
                Text(entry.isSharedDisk ? "Disk \(percent)%" : "\(percent)%").monospacedDigit()
                if entry.level != .normal {
                    Label(entry.level.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(entry.level.color).font(.caption)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.isSharedDisk ? "Usage of the shared disk, not of this volume alone" : "Volume usage")
            .accessibilityValue("\(percent) percent, \(entry.level.title)")
        } else {
            Text(entry.note ?? "Not known").foregroundStyle(.secondary).lineLimit(1).help(entry.note ?? "")
        }
    }
}

private func bytes(_ sample: VolumeSample) -> String {
    "\(Quantity.formatBytes(sample.usedBytes)) of \(Quantity.formatBytes(sample.capacityBytes))"
}

struct VolumeUsageView: View {
    let report: VolumeUsageReport
    let namespace: String?

    private var entries: [VolumeEntry] {
        namespace.map { ns in report.entries.filter { $0.namespace == ns } } ?? report.entries
    }

    var body: some View {
        VStack(spacing: 0) {
            DrydockLimitations(lines: report.limitations)
            if entries.isEmpty {
                ContentUnavailableView(report.limitations.isEmpty ? "No volume claims" : "Nothing could be shown", systemImage: "internaldrive",
                                       description: Text(report.limitations.isEmpty ? "There are no persistent volume claims here." : "See what could not be read above."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(entries) {
                    TableColumn("Claim") { Text($0.claim).help($0.claim) }.width(min: 120, ideal: 180)
                    TableColumn("Namespace") { Text($0.namespace) }.width(min: 80, ideal: 110)
                    TableColumn("Use") { VolumeUsageBar(entry: $0) }.width(min: 220, ideal: 280)
                    TableColumn("Used") { entry in
                        VStack(alignment: .leading) {
                            Text(entry.sample.map(bytes) ?? "–").monospacedDigit()
                            if entry.isSharedDisk { Text(VolumeEntry.sharedDiskNote).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .width(min: 130, ideal: 170)
                    TableColumn("Inodes") { entry in Text(entry.inodePercent.map { "\($0)%" } ?? "") }.width(min: 50, ideal: 60)
                    TableColumn("Storage class") { Text($0.storageClass ?? "–") }.width(min: 80, ideal: 100)
                    TableColumn("Pods") { entry in
                        let names = entry.pods.joined(separator: ", ")
                        Text(names).lineLimit(1).help(names)
                    }
                }
            }
        }
    }
}

/// The usage of one claim in its detail view: one node is asked, only while the view is visible.
struct VolumeUsageCard: View {
    let ctx: DetailContext
    @State private var entry: VolumeEntry?

    var body: some View {
        DetailCard("Usage") {
            if let entry {
                VolumeUsageBar(entry: entry)
                if let sample = entry.sample { KV(entry.isSharedDisk ? "Disk used" : "Used", bytes(sample)) }
                if let inodes = entry.inodePercent { KV(entry.isSharedDisk ? "Disk inodes used" : "Inodes used", "\(inodes)%") }
                if entry.isSharedDisk { Text(VolumeEntry.sharedDiskNote).font(.caption).foregroundStyle(.secondary) }
            } else {
                ProgressView("Asking the node…").controlSize(.small)
            }
        }
        .task(id: ctx.ref) {
            entry = nil
            guard let namespace = ctx.namespace else { return }
            let read = await VolumeUsageLoader.loadClaim(client: ctx.session.client, namespace: namespace, claim: ctx.ref.name)
            if !Task.isCancelled { entry = read }
        }
    }
}
