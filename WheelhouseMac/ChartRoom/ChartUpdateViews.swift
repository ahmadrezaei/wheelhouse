import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// The line above the release table: the update filter, how old the indexes are, and the existing refresh.
struct ChartUpdateBar: View {
    @Bindable var model: ReleasesModel
    @State private var updating = false
    @Environment(MacAppEnvironment.self) private var env
    @Environment(\.chartRoomCapabilities) private var capabilities

    var body: some View {
        HStack(spacing: Spacing.m) {
            Toggle("Updates available", isOn: $model.updatesOnly).toggleStyle(.checkbox)
            if model.updatesOnly, model.unresolvedCount > 0 {
                Text("\(model.unresolvedCount) release\(model.unresolvedCount == 1 ? "" : "s") not checked yet").font(.footnote).foregroundStyle(.secondary)
            }
            if model.stoppedAtLimit {
                Text("Stopped after \(model.visitLimit) releases; the others are checked as you scroll to them.").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if let days = ChartUpdates.staleIndexDays(lastUpdated: model.repositories?.lastUpdated ?? [:], now: Date()) {
                Label("Repository indexes are \(days) days old", systemImage: "clock.badge.exclamationmark").font(.footnote).foregroundStyle(Palette.warningText)
            }
            if capabilities.offers(.updateRepositories) {
                Button(updating ? "Refreshing…" : "Refresh Repositories") {
                    updating = true
                    Task {
                        _ = await RepositoryActions(makeCLI: { try await HelmToolbox.cli(paths: env.paths) }).update()
                        await model.loadRepositories()
                        updating = false
                    }
                }
                .disabled(updating)
            }
        }
        .padding(.horizontal, Spacing.l).padding(.vertical, 4)
        Divider()
    }
}

/// One cell of the Update column. A guess is worded as one, and never carried by colour alone.
struct ChartUpdateCell: View {
    let result: ChartUpdates.Result?
    let installed: String?
    var unreadable = false

    var body: some View {
        if let installed, let result, let text = result.text(installed: installed), let candidate = result.candidate {
            HStack(spacing: 4) {
                if case .available = result { Image(systemName: "arrow.up.circle.fill").foregroundStyle(Palette.warningText).accessibilityHidden(true) }
                else { Image(systemName: "questionmark.circle").foregroundStyle(.secondary).accessibilityHidden(true) }
                Text(text).monospacedDigit().lineLimit(1)
                if candidate.deprecated { FlagBadge("deprecated", tone: .warning) }
            }
            .help(text)
        } else if case .current(let current) = result, current.deprecated {
            HStack(spacing: 4) {
                Text("Up to date")
                FlagBadge("deprecated", tone: .warning)
            }
            .help("Nothing newer, and the chart is marked as deprecated")
        } else if case .current = result {
            Text("—").foregroundStyle(.secondary).help("Up to date in its repository")
        } else if installed == nil {
            // Nothing was looked up, so nothing was "not found".
            Text(unreadable ? "Could not be read" : "Not checked").font(.footnote).foregroundStyle(.secondary)
                .help(unreadable ? "The release record could not be read or decoded" : "The release record has not been read yet")
        } else {
            Text("—").foregroundStyle(.secondary).help("No newer version found")
        }
    }
}

/// The update of one release in its detail, with Upgrade… and, when the person turned it on, a look on Artifact Hub.
struct ChartUpdateNotice: View {
    let installed: ChartUpdates.Installed
    let indexes: [String: HelmRepositoryIndex]
    let lastUpdated: [String: Date]
    /// nil where the edition cannot run helm.
    let upgrade: ((ChartUpdates.Candidate) -> Void)?
    @State private var hub: [ArtifactHubPackage]?
    @State private var hubError: String?
    @State private var asking = false

    @State private var result = ChartUpdates.Result.unknown

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let candidate = result.candidate {
                HStack(spacing: Spacing.m) {
                    Label(title(result, candidate), systemImage: "arrow.up.circle")
                    if candidate.deprecated { FlagBadge("deprecated", tone: .warning) }
                    Spacer()
                    if let upgrade { Button("Upgrade…") { upgrade(candidate) }.help("Opens the upgrade sheet with \(candidate.reference) \(candidate.version)") }
                }
                if case .possible(_, let others) = result {
                    Text("A release does not record its repository, so this is not certain."
                         + (others.isEmpty ? "" : " Also listed in \(others.joined(separator: ", "))."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if case .current(let current) = result, current.deprecated {
                Label("This chart is marked as deprecated in its repository.", systemImage: "exclamationmark.triangle").foregroundStyle(Palette.warningText)
            }
            if let days = ChartUpdates.staleIndexDays(lastUpdated: lastUpdated, now: Date()) {
                Text("Repository indexes are \(days) days old.").font(.footnote).foregroundStyle(.secondary)
            }
            if ChartRoomSettings.isArtifactHubOn { artifactHub }
        }
        .font(.callout)
        .padding(.horizontal, Spacing.l).padding(.bottom, Spacing.s)
        .task(id: indexes) {
            let checked = await ChartUpdates.check(all: ["": installed], indexes: indexes)[""]
            if !Task.isCancelled { result = checked ?? .unknown }
        }
    }

    private func title(_ result: ChartUpdates.Result, _ candidate: ChartUpdates.Candidate) -> String {
        if case .available = result { return "Update: \(installed.version) → \(candidate.version) (\(candidate.bump.rawValue)) in \(candidate.repository)" }
        return "Possibly \(candidate.version) in \(candidate.repository) (\(candidate.bump.rawValue))"
    }

    @ViewBuilder private var artifactHub: some View {
        Button(asking ? "Asking Artifact Hub…" : "Look Up on Artifact Hub") { Task { await lookUp() } }.disabled(asking)
        if let hubError { Text(hubError).font(.footnote).foregroundStyle(Palette.criticalText) }
        if let hub {
            if hub.isEmpty { Text("Artifact Hub lists no chart with this name.").font(.footnote).foregroundStyle(.secondary) }
            ForEach(hub.prefix(5)) { package in
                Text("Possibly \(package.version) in \(package.repositoryName) (\(package.repositoryURL))")
                    .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func lookUp() async {
        guard let url = ArtifactHub.searchURL(query: installed.chart) else { return }
        asking = true
        hubError = nil
        defer { asking = false }
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            hub = ArtifactHub.decode(data).filter { $0.name == installed.chart }
        } catch {
            hub = nil
            hubError = "Artifact Hub could not be reached: \(error.localizedDescription)"
        }
    }
}
