import SwiftUI
import WheelhouseKit
import WheelhouseUI

extension SpyglassRow.Status {
    var symbol: String {
        switch self {
        case .same: "equal.circle"
        case .different: "notequal.circle.fill"
        case .onlyLeft: "arrow.left.circle.fill"
        case .onlyRight: "arrow.right.circle.fill"
        case .notCompared: "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .different, .onlyLeft, .onlyRight: Palette.warningText
        case .same, .notCompared: .secondary
        }
    }
}

/// The pane: two side pickers over either the namespace table or one object's diff.
struct SpyglassRootView: View {
    @State private var scope: SpyglassScope
    @State private var model = SpyglassModel()
    @State private var reload = 0
    @State private var selection: SpyglassRow.ID?
    @State private var search = ""
    @AppStorage("spyglass.onlyDifferences") private var onlyDifferences = true
    @AppStorage("spyglass.ignoreEnvironment") private var ignoreEnvironment = true
    @Environment(ClusterRegistry.self) private var registry
    @Environment(MacAppEnvironment.self) private var env
    @Environment(\.paneDestinationPusher) private var pane

    init(scope: SpyglassScope) { _scope = State(initialValue: scope) }

    private var options: SpyglassOptions { SpyglassOptions(ignoreEnvironment: ignoreEnvironment) }
    private struct RunID: Hashable { var scope: SpyglassScope; var reload: Int }
    private struct CompareID: Hashable { var generation: Int; var options: SpyglassOptions }

    var body: some View {
        VStack(spacing: 0) {
            sides
            Divider()
            controls
            maskingNote
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: RunID(scope: scope, reload: reload)) {
            selection = nil
            await model.load(scope, registry: registry)
        }
        .task(id: CompareID(generation: model.generation, options: options)) { await model.compare(options: options) }
        .accessibilityIdentifier("spyglass-root")
    }

    private func change(_ edit: (inout SpyglassScope) -> Void) {
        var next = scope
        edit(&next)
        if var object = next.object {
            object.clusterID = next.left
            object.namespace = object.kind.namespaced ? next.leftNamespace : nil
            next.object = object
        }
        guard next != scope else { return }
        scope = next
        pane?.replaceTop(with: .spyglass(next), in: env.workspace)
    }

    // MARK: Header

    private var sides: some View {
        HStack(alignment: .top, spacing: Spacing.l) {
            SpyglassSidePicker(title: "Left", cluster: scope.left, namespace: scope.leftNamespace,
                               showsNamespace: scope.object?.kind.namespaced != false,
                               pickCluster: { id in change { s in
                                   guard let id else { return }
                                   s.left = id
                                   if s.leftNamespace == nil { s.leftNamespace = registry.namespace(for: id) ?? "default" }
                               } },
                               pickNamespace: { name in change { $0.leftNamespace = name } })
            Image(systemName: "rectangle.split.2x1").foregroundStyle(.secondary).padding(.top, Spacing.l).accessibilityHidden(true)
            SpyglassSidePicker(title: "Right", cluster: scope.right, namespace: scope.rightNamespace,
                               showsNamespace: scope.object?.kind.namespaced != false,
                               pickCluster: { id in change { s in
                                   s.right = id
                                   if s.rightNamespace == nil, let id { s.rightNamespace = s.leftNamespace ?? registry.namespace(for: id) ?? "default" }
                               } },
                               pickNamespace: { name in change { $0.rightNamespace = name } })
        }
        .padding(Spacing.m)
    }

    private var controls: some View {
        HStack(spacing: Spacing.m) {
            if let object = scope.object {
                Label("\(object.kind.kind) \(object.name)", systemImage: object.kind.symbol).lineLimit(1).truncationMode(.middle)
                Button("Compare Whole Namespaces") { change { $0.object = nil } }
            } else {
                Toggle("Only differences", isOn: $onlyDifferences).toggleStyle(.checkbox)
                TextField("Filter", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 220).accessibilityLabel("Filter by name or kind")
            }
            Toggle("Ignore namespace, labels Helm adds, and image registry", isOn: $ignoreEnvironment).toggleStyle(.checkbox)
                .help("Also ignores Helm's meta.helm.sh and checksum/ annotations, and a Service's IP families.")
            Spacer()
            if model.phase == .loading { ProgressView().controlSize(.small).accessibilityLabel("Comparing") }
            Button { reload += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!SpyglassModel.isComplete(scope))
        }
        .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
    }

    private var maskingNote: some View {
        Text("Values that look like secrets are hidden. A secret without a telltale name or shape can still be visible.")
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, Spacing.m).padding(.bottom, Spacing.xs)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle:
            EmptyState(.empty(title: "Choose Both Sides", systemImage: "rectangle.split.2x1",
                              hint: "Pick a cluster and a namespace on each side. Both can be the same cluster. Nothing is changed on either."))
        case .loading:
            EmptyState(.loading)
        case .loaded:
            if scope.object != nil { objectContent } else { namespaceContent }
        }
    }

    @ViewBuilder private var objectContent: some View {
        if let left = model.leftObject, let right = model.rightObject {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array([("Left", left), ("Right", right)].enumerated()), id: \.offset) { _, side in
                    if case .failed(let reason) = side.1 { notice("\(side.0): \(reason)") }
                    if case .absent = side.1 { notice("\(side.0): there is no object with this name") }
                }
                if let l = document(left), let r = document(right) {
                    SpyglassDiffView(left: l, right: r, options: options)
                } else if let only = document(left) ?? document(right) {
                    // With one side missing or unreadable there is nothing to diff against; show what there is.
                    SpyglassYAMLView(document: only, options: options)
                } else {
                    Spacer()
                }
            }
        }
    }

    private func document(_ side: SpyglassModel.ObjectSide) -> SpyglassDocument? {
        if case .found(let d) = side { return d }
        return nil
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Palette.warningText)
            .padding(.horizontal, Spacing.m).padding(.vertical, 4)
    }

    @ViewBuilder private var namespaceContent: some View {
        let visible = SpyglassModel.visible(model.rows, onlyDifferences: onlyDifferences, search: search)
        let problems = SpyglassModel.notices(model.left).map { "Left · \($0)" } + SpyglassModel.notices(model.right).map { "Right · \($0)" }
        VStack(alignment: .leading, spacing: 0) {
            if !problems.isEmpty {
                ScrollView { VStack(alignment: .leading, spacing: 0) { ForEach(problems, id: \.self) { notice($0) } } }
                    .frame(maxHeight: 90).fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            if visible.isEmpty {
                EmptyState(.empty(title: emptyTitle(problems: problems), systemImage: "equal.circle",
                                  hint: onlyDifferences ? "Turn off Only differences to see every object." : "Nothing matches."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    table(visible).frame(minWidth: 420)
                    if let id = selection, let row = visible.first(where: { $0.id == id }) {
                        SpyglassDiffView(left: row.left, right: row.right, options: model.comparedOptions, unread: row.note).id(id).frame(minWidth: 380, idealWidth: 520)
                    }
                }
            }
        }
    }

    private func emptyTitle(problems: [String]) -> String {
        if model.rows.isEmpty { return problems.isEmpty ? "Nothing to Compare" : "Nothing Could Be Compared" }
        return problems.isEmpty ? "No Differences Found" : "No Differences in What Could Be Read"
    }

    private func table(_ rows: [SpyglassRow]) -> some View {
        Table(rows, selection: $selection) {
            TableColumn("Status") { row in
                Label(row.status.rawValue, systemImage: row.status.symbol).foregroundStyle(row.status.color)
            }.width(min: 100, ideal: 115)
            TableColumn("Kind") { row in Text(row.kind.title).foregroundStyle(.secondary) }.width(min: 90, ideal: 120)
            TableColumn("Name") { row in Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name) }.width(min: 120, ideal: 200)
            TableColumn("Summary") { row in Text(row.summary).foregroundStyle(.secondary).lineLimit(1).help(row.summary) }.width(min: 160, ideal: 360)
        }
    }
}

/// One side: which cluster, its environment, which namespace.
struct SpyglassSidePicker: View {
    let title: String
    let cluster: ClusterID?
    let namespace: String?
    let showsNamespace: Bool
    let pickCluster: (ClusterID?) -> Void
    let pickNamespace: (String) -> Void
    @State private var names: [String] = []
    @State private var more = false
    @State private var typed = ""
    @Environment(ClusterRegistry.self) private var registry

    private var config: ClusterConfig? { cluster.flatMap { registry.config(for: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Text(title).font(.headline)
                if let config { EnvBadge(config.environment) }
            }
            Picker("\(title) cluster", selection: Binding(get: { cluster }, set: pickCluster)) {
                if cluster == nil { Text("Choose a cluster").tag(ClusterID?.none) }
                ForEach(registry.clusters) { Text($0.name).tag(ClusterID?.some($0.id)) }
            }
            .labelsHidden()
            .accessibilityLabel("\(title) cluster")
            if showsNamespace {
                HStack(spacing: Spacing.s) {
                    TextField("Namespace", text: $typed).textFieldStyle(.roundedBorder).onSubmit(commit)
                        .accessibilityLabel("\(title) namespace")
                    Menu {
                        ForEach(names, id: \.self) { name in Button(name) { typed = name; pickNamespace(name) } }
                        if names.isEmpty { Text("The namespaces could not be listed. Type a name and press Return.") }
                        if more { Text("Only the first \(SpyglassLoader.namespaceLimit) are listed. Type a name and press Return.") }
                    } label: { Image(systemName: "chevron.down") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("\(title) namespace list")
                }
                .disabled(cluster == nil)
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
        .onChange(of: namespace, initial: true) { _, value in typed = value ?? "" }
        .task(id: cluster) {
            names = []
            more = false
            guard let cluster, let session = registry.session(for: cluster) else { return }
            guard let page = try? await SpyglassLoader(client: session.client, cluster: cluster).namespaceNames(), !Task.isCancelled else { return }
            (names, more) = page
        }
    }

    private func commit() {
        let value = typed.trimmingCharacters(in: .whitespaces)
        if !value.isEmpty { pickNamespace(value) }
    }
}
