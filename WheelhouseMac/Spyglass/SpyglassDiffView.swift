import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// One object on both sides: what differs, Secret keys, and the diff of the normalised YAML.
struct SpyglassDiffView: View {
    let left: SpyglassDocument?
    let right: SpyglassDocument?
    let options: SpyglassOptions
    /// Why a missing side means nothing: it could not be read.
    var unread: String?
    @State private var detail = Detail()
    @State private var expanded: Set<Int> = []
    @AppStorage("spyglass.sideBySide") private var sideBySide = true

    private struct Input: Hashable { var left: SpyglassDocument?; var right: SpyglassDocument?; var options: SpyglassOptions; var unread: String? }

    struct Detail: Sendable {
        var lines: [DiffLine] = []
        var differences: [String] = []
        var keys: [SpyglassDocument.SecretKey]?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                summary
                if let keys = detail.keys { secretKeys(keys) }
                HStack {
                    SectionHeader("Left → Right")
                    Spacer()
                    Picker("Layout", selection: $sideBySide) {
                        Text("Side by Side").tag(true)
                        Text("Inline").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 200).accessibilityLabel("Diff layout")
                }
                DiffView(rows: LineDiff.fold(detail.lines, context: 3, expanded: expanded), split: sideBySide) { expanded.insert($0) }
            }
            .padding(Spacing.m)
        }
        .task(id: Input(left: left, right: right, options: options, unread: unread)) {
            expanded = []
            let computed = await Self.detail(left, right, options: options, unread: unread != nil)
            if !Task.isCancelled { detail = computed }
        }
    }

    @concurrent
    static func detail(_ left: SpyglassDocument?, _ right: SpyglassDocument?, options: SpyglassOptions, unread: Bool) async -> Detail {
        let yaml = SpyglassDocument.yaml(left, right, options: options)
        var differences: [String] = []
        if let left, let right { differences = SpyglassDocument.differences(left, right, options: options) }
        return Detail(lines: LineDiff.diff(old: yaml.left, new: yaml.right), differences: differences,
                      keys: SpyglassDocument.secretKeys(left, right, otherSideUnread: unread))
    }

    /// The line that stands in place of "What differs" when there are not two sides; nil when there are.
    static func headline(hasLeft: Bool, hasRight: Bool, unread: String?) -> String? {
        if let unread { return unread }
        if hasLeft && hasRight { return nil }
        return hasLeft ? "Only on the left side" : "Only on the right side"
    }

    @ViewBuilder private var summary: some View {
        if let text = Self.headline(hasLeft: left != nil, hasRight: right != nil, unread: unread) {
            Label(text, systemImage: unread == nil ? "arrow.left.and.right" : "questionmark.circle")
                .foregroundStyle(Palette.warningText)
        } else if detail.differences.isEmpty {
            Label("The same on both sides", systemImage: "equal.circle").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader("What differs")
                ForEach(detail.differences, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
            }
        }
    }

    private func secretKeys(_ keys: [SpyglassDocument.SecretKey]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader("Keys")
            ForEach(keys) { key in
                let quiet = key.state == .same || key.state == .notCompared
                HStack {
                    Text(key.name).font(.whCode)
                    Spacer()
                    Label(key.state.rawValue,
                          systemImage: key.state == .same ? "equal.circle" : key.state == .notCompared ? "questionmark.circle" : "notequal.circle.fill")
                        .foregroundStyle(quiet ? Color.secondary : Palette.warningText)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// One side alone, when there is nothing to diff it against.
struct SpyglassYAMLView: View {
    let document: SpyglassDocument
    let options: SpyglassOptions
    @State private var text = ""

    private struct Input: Hashable { var document: SpyglassDocument; var options: SpyglassOptions }

    var body: some View {
        ScrollView { CodeView(text, language: .yaml).padding(Spacing.m) }
            .task(id: Input(document: document, options: options)) {
                let computed = await Self.yaml(document, options: options)
                if !Task.isCancelled { text = computed }
            }
    }

    @concurrent
    private static func yaml(_ document: SpyglassDocument, options: SpyglassOptions) async -> String {
        SpyglassDocument.yaml(document, nil, options: options).left
    }
}
