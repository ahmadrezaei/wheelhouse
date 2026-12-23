import SwiftUI
import WheelhouseDesktop
import WheelhouseKit
import WheelhouseUI

/// `WorkspaceDestination.logbook(scope)`.
struct LogbookRootView: View {
    let scope: LogbookScope
    @Environment(ClusterRegistry.self) private var registry

    var body: some View {
        if let session = registry.session(for: scope.clusterID) {
            LogbookView(session: session, scope: scope).id("\(scope.clusterID)|\(scope.object?.id ?? "")")
        } else {
            ContentUnavailableView("Cluster not found", systemImage: "questionmark.folder", description: Text("This cluster is no longer in your list."))
        }
    }
}

private struct LogbookView: View {
    let session: ClusterSession
    let scope: LogbookScope
    @Environment(ClusterRegistry.self) private var registry
    @Environment(MacAppEnvironment.self) private var env: MacAppEnvironment?
    @Environment(\.paneDestinationPusher) private var pushDestination
    @Environment(\.paneScreenIsCovered) private var isCovered
    @State private var model = LogbookModel()
    @State private var selection: NamespaceSelection
    @State private var focused: Bool

    init(session: ClusterSession, scope: LogbookScope) {
        self.session = session
        self.scope = scope
        _selection = State(initialValue: NamespaceSelection(scope.object?.namespace ?? scope.namespace))
        _focused = State(initialValue: scope.object != nil)
    }

    private var focus: LogbookTimeline.Focus? {
        guard focused, let object = scope.object else { return nil }
        return LogbookTimeline.Focus(kind: object.kind.kind, namespace: object.namespace, name: object.name)
    }
    private var key: LogbookModel.Key { LogbookModel.Key(namespace: selection.single, refresh: model.refreshCount) }
    private var events: ResourceStore<KubeEvent> { session.store(for: KubeEvent.self, namespace: selection.single) }

    var body: some View {
        let filters = model.filters(namespaces: selection.names.sorted(), focus: focus)
        let page = model.page
        VStack(spacing: 0) {
            header(page)
            Divider()
            content(page)
            Divider()
            Text(LogbookTimeline.honestyNote)
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.l).padding(.vertical, 6)
        }
        .navigationTitle(scope.object.map { "What Changed: \($0.name)" } ?? "What Changed")
        .paneSearchable(text: Bindable(model).search, prompt: "Filter changes")
        .paneToolbar {
            ToolbarItemGroup {
                NamespacePickerButton(session: session, selection: $selection)
                Menu {
                    ForEach(LogbookKind.allCases, id: \.self) { kind in
                        Toggle(kind.title, isOn: Binding(get: { model.kinds.contains(kind) },
                                                         set: { on in if on { model.kinds.insert(kind) } else { model.kinds.remove(kind) } }))
                    }
                    Divider()
                    Button("Show All Kinds") { model.kinds = Set(LogbookKind.allCases) }
                } label: {
                    Label("Kind of Change", systemImage: model.kinds.count == LogbookKind.allCases.count ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("Kind of change")
                Button { model.refreshCount += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(model.isLoading)
            }
        }
        .task(id: key) { await load(key) }
        .task(id: filters) { await model.render(filters) }
        // The shared event store runs only while this screen is visible.
        .whileVisible(id: "\(selection.single ?? "*")|\(isCovered)") {
            guard !isCovered else { return }
            await events.run()
        }
        .onChange(of: events.lastUpdated, initial: true) { model.update(events: events.items) }
        .onChange(of: model.loadedAt) { model.update(events: events.items) }
        .accessibilityIdentifier("logbook-root")
    }

    private func load(_ key: LogbookModel.Key) async {
        guard !session.credentialsMissing else { return }
        let activity = env?.activity
        let cluster = session.id
        await model.load(key, cluster: cluster, reads: LogbookReads(client: session.client)) {
            guard let activity else { return [] }
            let since = Date().addingTimeInterval(-LogbookRange.week.seconds)
            return await activity.records(ActivityQuery(cluster: cluster, since: since, limit: LogbookTimeline.maxEntries)).map(\.entry)
        }
    }

    private func header(_ page: LogbookTimeline.Page) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ContextLine(cluster: session.config, namespace: selection.isAll ? nil : selection.label, kind: "What Changed")
            HStack(spacing: Spacing.m) {
                Picker("Range", selection: Bindable(model).range) {
                    ForEach(LogbookRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).fixedSize()
                if model.isLoading { ProgressView().controlSize(.small).accessibilityLabel("Reading changes") }
                Text(summary(page)).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                if let object = scope.object {
                    Toggle("Only \(object.name)", isOn: $focused).toggleStyle(.checkbox)
                        .help("Show only \(object.kind.kind) \(object.name) and what it owns")
                }
            }
            ForEach(LogbookModel.problemLines(problems), id: \.self) { line in
                Label(line, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Palette.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Spacing.l).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private var problems: [LogbookProblem] {
        var out = model.problems
        if let error = events.error { out.append(LogbookProblem(source: "Events", message: LogbookText.clean(error.summary, limit: 200))) }
        return out
    }

    private func summary(_ page: LogbookTimeline.Page) -> String {
        if page.total > page.entries.count { return "Newest \(page.entries.count) of \(page.total) changes" }
        return "\(page.total) change\(page.total == 1 ? "" : "s")"
    }

    @ViewBuilder private func content(_ page: LogbookTimeline.Page) -> some View {
        if session.credentialsMissing {
            ContentUnavailableView("No credentials", systemImage: "key.slash", description: Text("Add this cluster's credentials to read its changes."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if page.entries.isEmpty {
            if model.loadedAt == nil || model.rendered == nil {
                ProgressView("Reading changes…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Never "nothing changed" when something could not be read.
                ContentUnavailableView("No changes to show", systemImage: "clock.arrow.circlepath",
                                       description: Text(problems.isEmpty ? "Nothing matches this range and these filters."
                                                                          : "Some sources could not be read, so this list may be missing changes."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            LogbookTable(rows: model.rows) { entry in
                if let destination = Self.destination(for: entry, cluster: session.id) { pushDestination?.push(destination) }
            }
        }
    }

    /// What opening an entry shows: the release, the GitOps app or the object.
    static func destination(for entry: LogbookEntry, cluster: ClusterID) -> WorkspaceDestination? {
        guard let object = entry.object else { return nil }
        if entry.kind == .helm, let namespace = object.namespace {
            return .helmRelease(HelmReleaseRef(clusterID: cluster, namespace: namespace, name: object.name, revision: nil))
        }
        guard let ref = object.ref(cluster: cluster), ref.namespace != nil || !ref.kind.namespaced else { return nil }
        return entry.kind == .gitops ? .gitopsApp(ref) : .route(.resourceDetail(ref))
    }
}
