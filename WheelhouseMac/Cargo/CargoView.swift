import SwiftUI
import AppKit
import WheelhouseKit
import WheelhouseUI

/// The files of one container.
struct CargoView: View {
    let ref: PodFilesRef

    @Environment(ClusterRegistry.self) private var registry
    @Environment(\.activityLog) private var activityLog
    @Environment(AppLockController.self) private var lock: AppLockController?
    @State private var model: CargoModel?
    @State private var selection: [RemoteEntry] = []

    var body: some View {
        Group {
            if let model { content(model) } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if model == nil {
                let made = CargoModel(ref: ref, registry: registry, activity: activityLog)
                made.isLocked = { [lock] in lock?.isLocked ?? false }
                model = made
            }
            await model?.prepare()
            model?.resume()
        }
        .onDisappear { model?.close() }
        .onChange(of: lock?.isLocked ?? false) { _, locked in if locked { model?.lockEngaged() } }
    }

    @ViewBuilder private func content(_ model: CargoModel) -> some View {
        VStack(spacing: 0) {
            header(model)
            Divider()
            switch model.phase {
            case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable(let why):
                ContentUnavailableView("Pod Files", systemImage: "folder", description: Text(why))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unconnected:
                ContentUnavailableView {
                    Label("Browse Files", systemImage: "folder")
                } description: {
                    Text("Listing files runs a command inside \(model.container ?? "the container").")
                } actions: {
                    Button("Browse Files\u{2026}") { model.requestAccess() }.buttonStyle(.glassProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .listing, .listed, .failed:
                browser(model)
            }
            footer(model)
        }
        .confirmSheet(Binding(get: { model.confirm }, set: { model.confirm = $0 }))
        .alert(questionTitle(model.question), isPresented: Binding(get: { model.question != nil }, set: { if !$0 { model.question = nil } }),
               presenting: model.question) { question in
            answers(question, model)
        } message: { question in
            Text(questionMessage(question))
        }
    }

    private func header(_ model: CargoModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let config = model.config { ContextLine(cluster: config, namespace: ref.pod.namespace, kind: "pod/\(ref.pod.name)") }
            HStack(spacing: 8) {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(model.history.isEmpty).accessibilityLabel("Back")
                Button { model.goUp() } label: { Image(systemName: "arrow.up") }
                    .disabled(model.path == "/" || !browsing(model)).accessibilityLabel("Up one folder")
                TextField("Path", text: Binding(get: { model.pathField }, set: { model.pathField = $0 }))
                    .textFieldStyle(.roundedBorder).font(.whCode).autocorrectionDisabled()
                    .onSubmit { model.goToTypedPath() }
                    .disabled(!browsing(model))
                    .accessibilityLabel("Folder path")
                if model.containers.count > 1 {
                    Picker("Container", selection: Binding(get: { model.container ?? "" }, set: { model.select(container: $0) })) {
                        ForEach(model.containers, id: \.self) { Text($0).tag($0) }
                    }
                    .fixedSize()
                }
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(!browsing(model)).accessibilityLabel("Refresh")
                Button("Download\u{2026}", systemImage: "arrow.down.to.line") { chooseDownloadFolder(model, selection) }
                    .disabled(selection.isEmpty || model.phase != .listed || model.isBusy)
                Button("Upload\u{2026}", systemImage: "arrow.up.to.line") { chooseUpload(model) }
                    .disabled(!model.canUpload)
            }
        }
        .padding(.horizontal, Spacing.l).padding(.vertical, 8)
        .background(.bar)
    }

    private func browsing(_ model: CargoModel) -> Bool {
        switch model.phase {
        case .listing, .listed, .failed: true
        default: false
        }
    }

    private func browser(_ model: CargoModel) -> some View {
        CargoTable(
            path: model.path, entries: model.listing.entries, canUpload: model.canUpload,
            onSelect: { selection = $0 },
            onOpen: { model.open($0) },
            onDownload: { chooseDownloadFolder(model, $0) },
            onDrop: { urls, folder in Task { await model.prepareUpload(urls, into: folder) } },
            promise: { entry, destination in model.pending(entry, to: destination) },
            fetch: { try await model.fetchForDrag($0) })
        .overlay {
            switch model.phase {
            case .listing: ProgressView()
            case .failed(let why):
                ContentUnavailableView {
                    Label("Can\u{2019}t Show This Folder", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(why).textSelection(.enabled)
                } actions: {
                    Button("Try Again") { model.refresh() }
                }
                .background(.background)
            case .listed where model.listing.entries.isEmpty:
                Text("This folder is empty.").foregroundStyle(.secondary).allowsHitTesting(false)
            default: EmptyView()
            }
        }
        .onChange(of: model.path) { selection = [] }
    }

    @ViewBuilder private func footer(_ model: CargoModel) -> some View {
        let listing = model.listing
        if model.phase == .listed, listing.unreadable > 0 || listing.dropped > 0 {
            Divider()
            Label([listing.unreadable > 0 ? "\(listing.unreadable) line(s) of the listing could not be read." : nil,
                   listing.dropped > 0 ? "Only the first \(listing.entries.count.formatted()) entries are shown." : nil].compactMap { $0 }.joined(separator: " "),
                  systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(Palette.warningText).padding(6)
        }
        if let transfer = model.transfer {
            Divider()
            HStack(spacing: 10) {
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                if let total = transfer.total, total > 0 {
                    ProgressView(value: min(1, Double(transfer.done) / Double(total))).accessibilityLabel(transfer.title)
                } else {
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                Text(ByteCountFormatter.string(fromByteCount: transfer.done, countStyle: .file)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Cancel") { model.cancelTransfer() }
            }
            .padding(.horizontal, Spacing.l).padding(.vertical, 8)
        } else if let notice = model.notice {
            Divider()
            HStack {
                Label(notice.text, systemImage: notice.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .foregroundStyle(notice.isError ? Palette.criticalText : Palette.healthyText)
                    .font(.callout).textSelection(.enabled).lineLimit(4)
                Spacer()
                Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).accessibilityLabel("Dismiss message")
            }
            .padding(.horizontal, Spacing.l).padding(.vertical, 8)
        }
    }

    // MARK: Panels

    private func chooseDownloadFolder(_ model: CargoModel, _ entries: [RemoteEntry]) {
        guard !entries.isEmpty, !model.isBusy else { return }
        let panel = NSOpenPanel()
        panel.title = "Download"
        panel.message = "Choose a folder for \(entries.count == 1 ? entries[0].name : "\(entries.count) items")."
        panel.prompt = "Download"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        // The entries and their folder are fixed before the panel opens.
        let shown = model.path
        model.dismissPanel = { panel.cancel(nil) }
        Task {
            let response = await panel.begin()
            model.dismissPanel = nil
            guard response == .OK, let folder = panel.url, model.path == shown else { return }
            model.download(entries, into: folder)
        }
    }

    private func chooseUpload(_ model: CargoModel) {
        let panel = NSOpenPanel()
        panel.title = "Upload"
        panel.message = "Choose files or folders to copy into \(model.path)."
        panel.prompt = "Upload"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        model.dismissPanel = { panel.cancel(nil) }
        Task {
            let response = await panel.begin()
            model.dismissPanel = nil
            guard response == .OK else { return }
            await model.prepareUpload(panel.urls)
        }
    }

    // MARK: Questions

    private func questionTitle(_ question: CargoModel.Question?) -> String {
        switch question {
        case .exists(let item, _): "\u{201C}\(item.destination.lastPathComponent)\u{201D} already exists"
        case .tooLarge: "This download is large"
        case nil: ""
        }
    }

    private func questionMessage(_ question: CargoModel.Question) -> String {
        switch question {
        case .exists: "Replace moves the old item to the Trash once the new one has arrived."
        case .tooLarge(_, let limit, _): "It is larger than \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .binary)). Nothing was saved."
        }
    }

    @ViewBuilder private func answers(_ question: CargoModel.Question, _ model: CargoModel) -> some View {
        switch question {
        case .exists(let item, let remaining):
            Button("Keep Both") { model.keepBoth(item, remaining: remaining) }
            Button("Replace", role: .destructive) { model.replace(item, remaining: remaining) }
            Button("Cancel", role: .cancel) {}
        case .tooLarge(let item, let limit, let remaining):
            ForEach([4, 16, 64] as [Int64], id: \.self) { factor in
                let next = CargoModel.raised(limit, by: factor)
                Button("Download up to \(ByteCountFormatter.string(fromByteCount: next, countStyle: .binary))") {
                    model.start([item] + remaining, limit: next)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
