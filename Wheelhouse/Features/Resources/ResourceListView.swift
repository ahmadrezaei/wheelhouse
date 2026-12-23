import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// S8: generic watch-backed list for any kind (built-in or custom) with kind-specific rows, search, sort, namespace and label filters,
/// swipe/context actions, and loading / empty / filtered-empty / forbidden / error states.
/// `clusterID == nil` means the current cluster; `namespace == nil` means All namespaces unless the registry selects one.
struct ResourceListView: View {
    @Environment(ClusterRegistry.self) private var registry
    let kind: ResourceKind
    var clusterID: ClusterID?
    var namespace: String?

    private var resolvedID: ClusterID? { clusterID ?? registry.currentCluster?.id }

    var body: some View {
        // Keyed on the cluster's config revision + session identity: a settings change rebuilds the screen and its ActionHost.
        if let id = resolvedID, let key = registry.screenKey(for: id), let session = registry.session(for: id) {
            ListScreen(session: session, baseKind: kind,
                       initialSelection: namespace != nil ? NamespaceSelection(namespace) : registry.namespaceSelection(for: session.id))
                .id(key)
        } else {
            EmptyState(.empty(title: "No Cluster", systemImage: "server.rack"))
        }
    }
}

struct ListScreen: View {
    let session: ClusterSession
    let baseKind: ResourceKind
    @Environment(AppRouter.self) var router
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.routeColumn) var column
    /// True under a pushed screen in a Mac pane: the list stops watching, polling and rebuilding, and catches up on Back. Never on iOS.
    @Environment(\.paneScreenIsCovered) var isCovered
    #if os(macOS)
    @Environment(\.paneDestinationPusher) var logbookPusher
    #endif

    @State var kind: ResourceKind
    /// The namespaces shown (empty/All = every namespace). A kind that is not namespaced ignores it.
    @State var selection: NamespaceSelection
    @State var search = ""
    @State var sort: ListSort = .status
    /// Mac table headers: a second click on the active column reverses the order (iOS never sets it).
    @State var sortReversed = false
    @State var labelSelector = ""
    @State var showLabelSheet = false
    @State var rows: [ListRowModel] = []
    @State var usage: [String: PodUsageSample] = [:]
    @State var columns: [CRDColumn] = []
    @State var cache = SummaryCache()
    @State var host: ActionHost
    @State var secretStores = SecretStoreCache()

    init(session: ClusterSession, baseKind: ResourceKind, initialSelection: NamespaceSelection) {
        self.session = session
        self.baseKind = baseKind
        _kind = State(initialValue: baseKind)
        _selection = State(initialValue: initialSelection)
        _host = State(initialValue: ActionHost(session: session))
    }

    var effectiveSelection: NamespaceSelection { kind.namespaced ? selection : .all }
    /// The single selected namespace, nil for All and for several (Create from YAML and the empty states use it).
    var effectiveNamespace: String? { effectiveSelection.single }
    /// What the context line shows: nil reads "All namespaces".
    var contextNamespace: String? { effectiveSelection.isAll ? nil : effectiveSelection.label }
    var selector: String? { labelSelector.isEmpty ? nil : labelSelector }
    var store: NamespaceStoreGroup {
        // Secret lists never hold values in memory (they are blanked on ingest); detail fetches the full object on demand.
        if kind == .secret { return secretStores.group(session: session, selection: effectiveSelection, labelSelector: selector) }
        return session.unstructuredStores(kind: kind, selection: effectiveSelection, labelSelector: selector)
    }
    /// Actions stay hidden on read-only clusters and while the cluster is unreachable (cached data only).
    /// With several namespaces the list stays actionable while at least one of them loaded; rows still check their own namespace.
    var canMutate: Bool { host.canMutate && store.stores.contains { $0.error == nil } }
    /// Row actions hide when the namespace the row lives in is unreachable or forbidden.
    func canMutate(_ row: ListRowModel) -> Bool {
        let group = store
        return host.canMutate && group.stores.contains { $0.error == nil } && group.error(forNamespace: row.object.metadata.namespace) == nil
    }
    var storeKey: String { "\(kind.id)|\(effectiveSelection.encoded)|\(labelSelector)" }
    var siblings: [ResourceKind] { baseKind.section == .custom ? [] : ResourceKind.builtIn(in: baseKind.section) }
    var hasFilters: Bool { !search.isEmpty || !labelSelector.isEmpty }

    private struct Token: Hashable { var key: String; var updated: [Date?]; var search: String; var sort: ListSort; var reversed: Bool; var usageCount: Int; var columns: Int }
    private var token: Token { Token(key: storeKey, updated: store.updateStamps, search: search, sort: sort, reversed: sortReversed, usageCount: usage.count, columns: columns.count) }

    var body: some View {
        let store = store
        Group {
            if store.isLoading { loading }
            // With several namespaces the error screen is for when none of them loaded; otherwise the list (or its empty state) shows
            // what did load, under a banner naming the namespaces that failed.
            else if let error = store.error, store.items.isEmpty, store.stores.allSatisfy({ $0.error != nil }) { errorState(error) }
            else { platformList(store) }
        }
        .navigationTitle(kind.displayName)
        .whLargeNavigationTitle()
        .paneSearchable(text: $search, prompt: "Search name, label, image", drawer: true)
        .paneToolbar { toolbar }
        .refreshable { await store.refresh() }
        .task(id: "\(storeKey)|\(isCovered)") { if !isCovered { await store.run() } }
        .task(id: "\(storeKey)|\(isCovered)") { if !isCovered { await pollUsage() } }
        .task(id: kind.id) { await loadColumns() }
        .onChange(of: token, initial: true) { if !isCovered { rebuild() } }
        .onChange(of: isCovered) { _, covered in if !covered { rebuild() } }
        .onChange(of: kind) { _, new in if !ListSort.available(for: new).contains(sort) { sort = .status } }
        .sheet(isPresented: $showLabelSheet) { LabelFilterSheet(applied: $labelSelector, suggestions: labelSuggestions(store)) }
        .actionHost(host)
    }

    // MARK: Content

    @ViewBuilder func platformList(_ store: NamespaceStoreGroup) -> some View {
        #if os(macOS)
        macList(store)
        #else
        list(store)
        #endif
    }

    func list(_ store: NamespaceStoreGroup) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    ContextLine(cluster: session.config, namespace: contextNamespace, kind: kind.displayName, showsNamespace: kind.namespaced)
                    Text(summaryLine(store)).font(.footnote).foregroundStyle(.secondary)
                    if siblings.count > 1 { kindChips }
                    if !labelSelector.isEmpty { filterChip }
                    if let error = store.error, case .unreachable = error {
                        StateBanner(.cached(age: Format.age(from: store.lastUpdated)))
                    } else if let error = store.error, case .forbidden = error {
                        StateBanner(.partiallyForbidden(detail: error.summary))
                    }
                }
                .listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            Section {
                ForEach(rows) { row in
                    RouteLink(route: .resourceDetail(ResourceRef(clusterID: session.id, kind: kind, namespace: row.object.metadata.namespace, name: row.object.metadata.name))) {
                        ObjectRow(kind: kind, object: row.object, summary: row.summary, usage: usageSample(row), showNamespace: effectiveNamespace == nil && kind.namespaced, extraColumns: row.extra)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) { trailingSwipe(row) }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) { leadingSwipe(row) }
                    .contextMenu { menu(row) }
                }
            }
        }
        .whGroupedListStyle()
        .animation(reduceMotion ? nil : .default, value: rows.map(\.id))
        .overlay {
            if store.phase == .loaded, store.items.isEmpty { emptyState }
            else if !store.items.isEmpty, rows.isEmpty, hasFilters { filteredEmpty }
        }
    }

    var loading: some View {
        ScrollView { SkeletonList(rows: 8).padding(.top, Spacing.m) }.scrollDisabled(true)
    }

    func errorState(_ error: KubeError) -> some View {
        EmptyState(EmptyStateKind(error: error, clusterName: session.config.name)) {
            VStack {
                if case .forbidden = error, !effectiveSelection.isAll {
                    Button("Show All Namespaces") { setNamespace(nil) }.buttonStyle(.bordered)
                }
                Button("Retry") { Task { await store.refresh() } }.buttonStyle(.borderedProminent)
            }
        }
    }

    var emptyState: some View {
        EmptyState(.empty(title: "No \(kind.displayName)\(effectiveSelection.isAll ? "" : " in \(effectiveSelection.label)")", systemImage: kind.symbol,
                          hint: labelSelector.isEmpty ? "Nothing to show here yet." : "No objects match \(labelSelector).")) {
            VStack {
                if !effectiveSelection.isAll { Button("Show All Namespaces") { setNamespace(nil) }.buttonStyle(.bordered) }
                if !labelSelector.isEmpty { Button("Clear Label Filter") { labelSelector = "" }.buttonStyle(.bordered) }
                if canMutate { Button("Create from YAML") { router.push(.createYAML(session.id, namespace: effectiveNamespace)) }.buttonStyle(.bordered) }
            }
        }
    }

    var filteredEmpty: some View {
        EmptyState(.filteredEmpty(filter: search.isEmpty ? labelSelector : search)) {
            Button("Clear Filters") { search = ""; labelSelector = "" }.buttonStyle(.bordered)
        }
        .background(Palette.groupedBackground)
    }

    func summaryLine(_ store: NamespaceStoreGroup) -> String {
        let count = rows.count == store.items.count ? "\(rows.count)" : "\(rows.count) of \(store.items.count)"
        return "\(count) \(kind.displayName.lowercased()) · sorted by \(sort.rawValue.lowercased())\(store.isRefreshing ? " · Updating…" : "")"
    }

    var kindChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(siblings) { k in
                    Button { kind = k; rows = [] } label: {
                        Label(k.displayName, systemImage: k.symbol).font(.footnote.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 6)
                            .background(k == kind ? Palette.tint.opacity(0.18) : Palette.fieldFill, in: Capsule())
                            .foregroundStyle(k == kind ? Palette.tintText : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(k == kind ? .isSelected : [])
                }
            }
        }
    }

    var filterChip: some View {
        Button { labelSelector = "" } label: {
            HStack(spacing: 6) {
                Image(systemName: "tag").imageScale(.small)
                Text(labelSelector).font(.whCodeSmall).lineLimit(1)
                Image(systemName: "xmark.circle.fill").imageScale(.small).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6).background(Palette.tint.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel("Label filter \(labelSelector). Tap to clear.")
    }

    // MARK: Toolbar

    /// iOS keeps the single-select menu; the Mac has the multi-select popover.
    @ViewBuilder var namespacePicker: some View {
        #if os(macOS)
        NamespacePickerButton(session: session, selection: $selection)
        #else
        NamespaceMenu(session: session, namespace: Binding(get: { selection.single }, set: { selection = NamespaceSelection($0) }))
        #endif
    }

    @ToolbarContentBuilder var toolbar: some ToolbarContent {
        if kind.namespaced {
            ToolbarItem(placement: .whTrailing) {
                namespacePicker
            }
        }
        ToolbarItem(placement: .whTrailing) {
            Menu {
                Section("Sort by") {
                    Picker("Sort", selection: $sort) {
                        ForEach(ListSort.available(for: kind)) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
                    }
                }
                Button { showLabelSheet = true } label: { Label(labelSelector.isEmpty ? "Filter by Labels…" : "Edit Label Filter…", systemImage: "tag") }
                if !labelSelector.isEmpty { Button(role: .destructive) { labelSelector = "" } label: { Label("Clear Label Filter", systemImage: "xmark") } }
                if canMutate {
                    Divider()
                    Button { router.push(.createYAML(session.id, namespace: effectiveNamespace)) } label: { Label("Create from YAML…", systemImage: "plus.square.on.square") }
                }
            } label: { Image(systemName: labelSelector.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") }
            .accessibilityLabel("Sort and filter")
        }
    }

    // MARK: Actions

    func target(_ row: ListRowModel) -> ResourceTarget { ResourceTarget(kind: kind, object: row.object) }

    @ViewBuilder func trailingSwipe(_ row: ListRowModel) -> some View {
        if canMutate(row) {
            let t = target(row)
            Button(role: .destructive) { host.delete(t) } label: { Label("Delete", systemImage: "trash") }
            switch kind.kind {
            case "Deployment", "StatefulSet", "DaemonSet":
                Button { host.restart(t) } label: { Label("Restart", systemImage: "arrow.triangle.2.circlepath") }.tint(Palette.info)
            default: EmptyView()
            }
            switch kind.kind {
            case "Deployment", "StatefulSet", "ReplicaSet":
                Button { host.scale(t) } label: { Label("Scale", systemImage: "plusminus") }.tint(Palette.warning)
            case "Node": Button { host.drain(t) } label: { Label("Drain", systemImage: "arrow.down.to.line") }.tint(Palette.warning)
            case "CronJob": Button { host.trigger(t) } label: { Label("Trigger", systemImage: "play.fill") }.tint(Palette.info)
            default: EmptyView()
            }
        }
    }

    @ViewBuilder func leadingSwipe(_ row: ListRowModel) -> some View {
        if canMutate(row) {
            let t = target(row)
            switch kind.kind {
            case "Node":
                Button { host.cordon(t) } label: { Label(t.isCordoned ? "Uncordon" : "Cordon", systemImage: t.isCordoned ? "play.circle" : "nosign") }.tint(t.isCordoned ? Palette.healthy : Palette.warning)
            case "CronJob":
                Button { host.suspend(t) } label: { Label(t.isSuspended ? "Resume" : "Suspend", systemImage: t.isSuspended ? "play.circle" : "pause.circle") }.tint(Palette.warning)
            default: EmptyView()
            }
        }
    }

    @ViewBuilder func menu(_ row: ListRowModel) -> some View {
        let t = target(row)
        let ref = ResourceRef(clusterID: session.id, kind: kind, namespace: row.object.metadata.namespace, name: row.object.metadata.name)
        Button { Pasteboard.copy(row.object.metadata.name) } label: { Label("Copy Name", systemImage: "doc.on.doc") }
        if kind != .secret {
            Button { Pasteboard.copy(ResourceExport.yaml(row.object.raw)) } label: { Label("Copy YAML", systemImage: "doc.on.clipboard") }
        }
        Button { router.push(.yaml(ref), from: column) } label: { Label("View YAML", systemImage: "curlybraces") }
        if kind == .pod {
            Button { router.push(.logs(ref, container: nil, previous: false), from: column) } label: { Label("Logs", systemImage: "text.alignleft") }
        }
        if canMutate(row) {
            Divider()
            switch kind.kind {
            case "Deployment", "StatefulSet", "DaemonSet":
                Button { host.restart(t) } label: { Label("Restart", systemImage: "arrow.triangle.2.circlepath") }
            default: EmptyView()
            }
            switch kind.kind {
            case "Deployment", "StatefulSet", "ReplicaSet": Button { host.scale(t) } label: { Label("Scale…", systemImage: "plusminus") }
            case "Node":
                Button { host.cordon(t) } label: { Label(t.isCordoned ? "Uncordon" : "Cordon", systemImage: "nosign") }
                Button { host.drain(t) } label: { Label("Drain…", systemImage: "arrow.down.to.line") }
            case "CronJob":
                Button { host.suspend(t) } label: { Label(t.isSuspended ? "Resume" : "Suspend", systemImage: "pause.circle") }
                Button { host.trigger(t) } label: { Label("Trigger Now", systemImage: "play.fill") }
            default: EmptyView()
            }
            Button(role: .destructive) { host.delete(t) } label: { Label("Delete…", systemImage: "trash") }
        }
    }

    func setNamespace(_ ns: String?) {
        selection = NamespaceSelection(ns)
    }

    // MARK: Data

    func rebuild() {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var built: [ListRowModel] = store.items.compactMap { obj in
            let s = cache.summary(kind: kind, object: obj)
            if !q.isEmpty, !s.searchText.contains(q) { return nil }
            return ListRowModel(object: obj, summary: s, extra: extraColumns(for: obj))
        }
        built.sort(by: comparator())
        if sortReversed { built.reverse() }
        rows = built
    }

    func comparator() -> (ListRowModel, ListRowModel) -> Bool {
        let u = usage
        func use(_ r: ListRowModel) -> PodUsageSample? { usageSample(r, in: u) }
        let byName: (ListRowModel, ListRowModel) -> Bool = { ($0.object.metadata.namespace ?? "", $0.object.metadata.name) < ($1.object.metadata.namespace ?? "", $1.object.metadata.name) }
        switch sort {
        case .name: return byName
        case .status: return { $0.summary.severityRank != $1.summary.severityRank ? $0.summary.severityRank < $1.summary.severityRank : byName($0, $1) }
        case .age: return { ($0.object.metadata.creationTimestamp ?? .distantPast) > ($1.object.metadata.creationTimestamp ?? .distantPast) }
        case .restarts: return { $0.summary.restarts != $1.summary.restarts ? $0.summary.restarts > $1.summary.restarts : byName($0, $1) }
        case .cpu: return { (use($0)?.cpuCores ?? -1) != (use($1)?.cpuCores ?? -1) ? (use($0)?.cpuCores ?? -1) > (use($1)?.cpuCores ?? -1) : byName($0, $1) }
        case .memory: return { (use($0)?.memoryBytes ?? -1) != (use($1)?.memoryBytes ?? -1) ? (use($0)?.memoryBytes ?? -1) > (use($1)?.memoryBytes ?? -1) : byName($0, $1) }
        }
    }

    func usageSample(_ row: ListRowModel, in map: [String: PodUsageSample]? = nil) -> PodUsageSample? {
        let m = map ?? usage
        switch kind.kind {
        case "Pod": return m["\(row.object.metadata.namespace ?? "")/\(row.object.metadata.name)"]
        case "Node": return m[row.object.metadata.name]
        default: return nil
        }
    }

    func extraColumns(for obj: Unstructured) -> [String] {
        columns.prefix(3).compactMap { col in
            JSONPathLite.display(JSONPathLite.evaluate(col.jsonPath, in: obj.raw)).flatMap { $0.isEmpty ? nil : "\(col.name): \($0)" }
        }
    }

    func labelSuggestions(_ store: NamespaceStoreGroup) -> [String] {
        var counts: [String: Int] = [:]
        for o in store.items { for (k, v) in o.metadata.labels where !k.hasPrefix("pod-template-hash") { counts["\(k)=\(v)", default: 0] += 1 } }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(8).map(\.key)
    }

    /// metrics-server usage, refreshed every 30 s while the list is on screen.
    func pollUsage() async {
        guard kind == .pod || kind == .node else { usage = [:]; return }
        let client = session.client, kind = kind, namespaces = effectiveSelection.names
        var failures = 0
        while !Task.isCancelled {
            // Low Power Mode / hot device: keep what we have, stop sampling.
            if !EnergyPolicy.current.allowsLiveSampling, !usage.isEmpty {
                try? await Task.sleep(for: .seconds(EnergyPolicy.current.interval(30)))
                continue
            }
            do {
                var map: [String: PodUsageSample] = [:]
                if kind == .pod {
                    for m in try await client.podMetrics(namespaces: namespaces) { map["\(m.metadata.namespace ?? "")/\(m.metadata.name)"] = PodUsageSample(cpuCores: m.cpuCores, memoryBytes: m.memoryBytes) }
                } else {
                    for m in try await client.nodeMetrics() { map[m.metadata.name] = PodUsageSample(cpuCores: m.cpuCores, memoryBytes: m.memoryBytes) }
                }
                usage = map
                failures = 0
            } catch {
                // metrics-server hiccups must not end polling for good: back off (30 s → 5 min) and keep trying.
                if Task.isCancelled { return }
                usage = [:]
                failures += 1
            }
            try? await Task.sleep(for: .seconds(EnergyPolicy.current.interval(failures == 0 ? 30 : min(30 * Double(1 << min(failures, 4)), 300))))
        }
    }

    /// Custom resources: columns from the CRD's `additionalPrinterColumns` (evaluated client-side with a JSONPath subset).
    func loadColumns() async {
        columns = []
        guard kind.section == .custom else { return }
        guard let raw = try? await session.client.getRaw(.customResourceDefinition, name: "\(kind.plural).\(kind.group)", namespace: nil),
              let crd = try? raw.decode(CustomResourceDefinition.self) else { return }
        let version = crd.spec.versions.first { $0.name == kind.version } ?? crd.spec.versions.first
        columns = (version?.additionalPrinterColumns ?? []).filter { ($0.priority ?? 0) == 0 && $0.name != "Age" && $0.name != "Name" }.map { CRDColumn(name: $0.name, jsonPath: $0.jsonPath) }
    }
}

struct CRDColumn: Hashable { var name: String; var jsonPath: String }
