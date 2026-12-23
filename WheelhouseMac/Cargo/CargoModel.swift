import Foundation
import Observation
import WheelhouseKit
import WheelhouseUI

/// One Pod Files pane: which container and folder it shows, and the one transfer it may be running.
@MainActor @Observable
final class CargoModel {
    enum Phase: Equatable {
        case loading
        case unavailable(String)
        /// Nothing has run in the container yet: the person has not agreed.
        case unconnected
        case listing
        case listed
        case failed(String)
    }

    struct Transfer: Equatable {
        var title: String
        var done: Int64 = 0
        /// nil when the size is not known in advance.
        var total: Int64?
    }

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    /// An item that would replace something on this Mac, or a download over the size limit: the person decides.
    enum Question: Equatable {
        case exists(PendingDownload, remaining: [PendingDownload])
        case tooLarge(PendingDownload, limit: Int64, remaining: [PendingDownload])
    }

    /// One item to fetch, with everything fixed at the time it was chosen: switching containers does not retarget it.
    struct PendingDownload: Equatable {
        var path: String
        var destination: URL
        var size: Int64?
        var kind: RemoteEntry.Kind
        var doubt: RemoteEntry.Doubt?
        var container: String?
        /// The person chose "Replace": the old item goes to the Trash once the new one is complete.
        var replaces = false
    }

    let pod: ResourceRef
    private(set) var phase: Phase = .loading
    private(set) var containers: [String] = []
    private(set) var container: String?
    private(set) var path = "/"
    var pathField = "/"
    private(set) var listing = RemoteListing()
    private(set) var history: [String] = []
    private(set) var transfer: Transfer?
    var notice: Notice?
    var confirm: ConfirmRequest?
    var question: Question?

    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var transferTask: Task<Void, Never>?
    @ObservationIgnored private var connected = false
    @ObservationIgnored private var dragTail: Task<Void, Never>?
    @ObservationIgnored private var cancellations = 0
    @ObservationIgnored private let registry: ClusterRegistry
    @ObservationIgnored private let activity: any ActivityLogging
    /// Tests give a transfer over fake sockets.
    @ObservationIgnored var makeTransfer: (() -> PodTransfer?)?
    /// "Replace" moves the old item to the Trash; tests replace this.
    @ObservationIgnored var trash: @Sendable (URL) throws -> URL? = { item in
        var trashed: NSURL?
        try FileManager.default.trashItem(at: item, resultingItemURL: &trashed)
        return trashed as URL?
    }
    /// App Lock: nothing chosen or confirmed takes effect while it is on.
    @ObservationIgnored var isLocked: @MainActor () -> Bool = { false }
    /// Closes the file panel that is open, if one is.
    @ObservationIgnored var dismissPanel: (@MainActor () -> Void)?

    init(ref: PodFilesRef, registry: ClusterRegistry, activity: any ActivityLogging) {
        pod = ref.pod
        container = ref.container
        self.registry = registry
        self.activity = activity
    }

    var config: ClusterConfig? { registry.config(for: pod.clusterID) }
    var isBusy: Bool { transfer != nil }
    var canUpload: Bool { phase == .listed && !isBusy && config?.readOnly == false }

    private func podTransfer() -> PodTransfer? {
        if let makeTransfer { return makeTransfer() }
        guard let session = registry.session(for: pod.clusterID), let namespace = pod.namespace else { return nil }
        let registry = registry, id = pod.clusterID
        return PodTransfer(cluster: { await MainActor.run { registry.config(for: id) } },
                           open: KubePodExecSocket.opener(client: session.client, namespace: namespace, pod: pod.name))
    }

    // MARK: Connecting

    /// Reads the pod (no command runs in it) to offer its running containers.
    func prepare() async {
        guard phase == .loading else { return }
        guard let config, let session = registry.session(for: pod.clusterID), let namespace = pod.namespace else { phase = .unavailable("This cluster was removed."); return }
        if config.isDemo { phase = .unavailable("Pod files are not available in Demo mode."); return }
        if !config.allowsPodFiles { phase = .unavailable(MutationPolicy.readOnlyReason); return }
        do {
            let p = try await session.client.get(Pod.self, name: pod.name, namespace: namespace)
            let running = ((p.status?.containerStatuses ?? []) + (p.status?.ephemeralContainerStatuses ?? [])).filter { $0.state?.running != nil }.map(\.name)
            containers = running
            if running.isEmpty { phase = .unavailable("No container in this pod is running."); return }
            if container.map({ !running.contains($0) }) ?? true {
                let preferred = p.metadata.annotations["kubectl.kubernetes.io/default-container"]
                container = preferred.flatMap { running.contains($0) ? $0 : nil } ?? running.first
            }
        } catch let error as KubeError {
            if case .notFound = error { phase = .unavailable("The pod no longer exists."); return }
            // Not allowed to read the pod: exec may still work.
        } catch {}
        phase = .unconnected
    }

    /// Asked once per pane; Production types the pod name.
    func requestAccess() {
        guard let config, let namespace = pod.namespace else { return }
        confirm = ConfirmRequest.exec(
            title: "Browse files in \(pod.name)?",
            message: "Wheelhouse runs \u{201C}ls\u{201D} and \u{201C}tar\u{201D} inside the container to list and copy files.",
            verb: "Browse Files", cluster: config, namespace: namespace, resource: "pod/\(pod.name)", confirmationText: pod.name,
            facts: [.init("Container", container ?? "default")],
            action: { [weak self] in self?.connect() })
    }

    func connect() {
        guard !isLocked(), config?.allowsPodFiles == true else { return }
        connected = true
        load("/", recording: false)
    }

    // MARK: Navigation

    func open(_ entry: RemoteEntry) {
        guard entry.kind == .directory || entry.kind == .link, let next = try? RemotePath.join(path, entry.name) else { return }
        guard entry.doubt != nil else { load(next); return }
        let from = path, container = container
        Task {
            do {
                try await check(next, kind: entry.kind, doubt: entry.doubt, container: container)
                if path == from, self.container == container { load(next) }
            } catch {
                notice = Notice(text: Self.describe(error), isError: true)
            }
        }
    }

    /// A name the listing may have got wrong is looked up exactly before anything is done with it, or refused.
    private func check(_ path: String, kind: RemoteEntry.Kind, doubt: RemoteEntry.Doubt?, container: String?) async throws {
        guard let doubt else { return }
        guard doubt == .unsure, let worker = podTransfer() else { throw PodTransferError.ambiguousName(RemotePath.name(of: path) ?? path) }
        try await worker.confirm(path, kind: kind, container: container)
    }

    func goUp() { if path != "/" { load(RemotePath.parent(of: path)) } }

    func goBack() {
        guard let previous = history.popLast() else { return }
        load(previous, recording: false)
    }

    func goToTypedPath() {
        guard let typed = try? RemotePath.normalize(pathField) else {
            notice = Notice(text: "Enter a path that starts with /.", isError: true)
            return
        }
        load(typed)
    }

    func select(container name: String) {
        guard name != container else { return }
        cancelTransfer()
        confirm = nil
        question = nil
        container = name
        history = []
        if connected { load("/", recording: false) }
    }

    func refresh() { load(path, recording: false) }

    /// The pane is back after `close` cancelled a listing.
    func resume() { if phase == .listing { refresh() } }

    func load(_ next: String, recording: Bool = true) {
        guard connected, let transfer = podTransfer() else { return }
        listTask?.cancel()
        if recording, next != path { history.append(path) }
        path = next
        pathField = next
        phase = .listing
        listing = RemoteListing()
        let container = container
        listTask = Task { [weak self] in
            do {
                let result = try await transfer.list(next, container: container)
                guard !Task.isCancelled, let self else { return }
                listing = result
                phase = .listed
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(Self.describe(error))
            }
        }
    }

    // MARK: Download

    /// What fetching `entry` of the shown folder to `destination` means right now.
    func pending(_ entry: RemoteEntry, to destination: URL) -> PendingDownload? {
        guard let remote = try? RemotePath.join(path, entry.name) else { return nil }
        return PendingDownload(path: remote, destination: destination, size: entry.kind == .file ? entry.size : nil, kind: entry.kind,
                               doubt: entry.doubt, container: container)
    }

    /// Downloads the named entries of this folder into a folder the person chose.
    func download(_ entries: [RemoteEntry], into folder: URL) {
        start(entries.compactMap { pending($0, to: folder.appending(path: $0.name)) })
    }

    func start(_ items: [PendingDownload], limit: Int64 = TransferLimits.defaultBytes) {
        guard !isLocked(), !isBusy, let first = items.first else { return }
        let rest = Array(items.dropFirst())
        if !first.replaces, FileManager.default.fileExists(atPath: first.destination.path) {
            question = .exists(first, remaining: rest)
            return
        }
        // Set now, so nothing else starts before the task's first turn.
        transfer = Transfer(title: Self.title(first), total: first.size)
        transferTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await fetch(first, limit: limit)
                notice = Notice(text: Self.summary(result), isError: false)
                transfer = nil
                start(rest)
            } catch TarError.tooLarge(let reached) {
                transfer = nil
                question = .tooLarge(first, limit: reached, remaining: rest)
            } catch is CancellationError {
                transfer = nil
                notice = Notice(text: "Download cancelled. Nothing was saved.", isError: false)
            } catch {
                transfer = nil
                notice = Notice(text: Self.describe(error), isError: true)
            }
        }
    }

    private static func title(_ item: PendingDownload) -> String { "Downloading \(RemotePath.name(of: item.path) ?? item.path)" }

    /// One download, recorded in the activity log. Also used by a drag to the Finder.
    func fetch(_ item: PendingDownload, limit: Int64 = TransferLimits.defaultBytes) async throws -> DownloadResult {
        try Task.checkCancellation()
        guard !isLocked() else { throw CancellationError() }
        guard let worker = podTransfer() else { throw PodTransferError.refused("This cluster was removed.") }
        transfer = Transfer(title: Self.title(item), total: item.size)
        let object = "pod/\(pod.name):\(item.path)"
        do {
            try await check(item.path, kind: item.kind, doubt: item.doubt, container: item.container)
            let result = try await worker.download(item.path, container: item.container, to: item.destination, limits: TransferLimits(maxBytes: limit),
                                                   replacing: item.replaces ? trash : nil, progress: progressReporter())
            record("download", object, "ok")
            return result
        } catch {
            record("download", object, error is CancellationError ? "cancelled" : "failed: \(Self.describe(error))")
            throw error
        }
    }

    /// The next limit to offer, without running past what a number can hold.
    static func raised(_ limit: Int64, by factor: Int64) -> Int64 {
        let (value, overflow) = limit.multipliedReportingOverflow(by: factor)
        return overflow ? .max : value
    }

    /// A file dragged to the Finder: the same download, shown and cancellable like any other. Several dragged rows take their turns;
    /// Cancel also drops the ones still waiting.
    func fetchForDrag(_ item: PendingDownload) async throws {
        let previous = dragTail, generation = cancellations
        let turn = Task {
            await previous?.value
            guard generation == cancellations else { throw CancellationError() }
            guard !isBusy else { throw PodTransferError.refused("Another transfer is running.") }
            try await runDrag(item)
        }
        dragTail = Task { _ = await turn.result }
        try await turn.value
    }

    private func runDrag(_ item: PendingDownload) async throws {
        transfer = Transfer(title: "Downloading \(RemotePath.name(of: item.path) ?? item.path)", total: item.size)
        defer { transfer = nil }
        let download = Task { try await fetch(item) }
        transferTask = Task { await withTaskCancellationHandler { _ = await download.result } onCancel: { download.cancel() } }
        do {
            notice = Notice(text: Self.summary(try await download.value), isError: false)
        } catch {
            notice = Notice(text: error is CancellationError ? "Download cancelled. Nothing was saved." : Self.describe(error), isError: !(error is CancellationError))
            throw error
        }
    }

    /// The answer to ``Question``. The old item stays until the new one has arrived.
    func replace(_ item: PendingDownload, remaining: [PendingDownload]) {
        var item = item
        item.replaces = true
        start([item] + remaining)
    }

    func keepBoth(_ item: PendingDownload, remaining: [PendingDownload]) {
        var item = item
        item.destination = Self.unused(item.destination)
        start([item] + remaining)
    }

    static func unused(_ url: URL) -> URL {
        let folder = url.deletingLastPathComponent(), ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var number = 2
        while true {
            let candidate = folder.appending(path: ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }

    // MARK: Upload

    /// Walks the chosen files and asks: every upload is confirmed with what goes where.
    func prepareUpload(_ urls: [URL], into folder: RemoteEntry? = nil) async {
        guard !isLocked(), canUpload, let namespace = pod.namespace, !urls.isEmpty else { return }
        var target = path
        let container = container
        if let folder {
            guard let inner = try? RemotePath.join(path, folder.name) else { return }
            do { try await check(inner, kind: folder.kind, doubt: folder.doubt, container: container) } catch {
                notice = Notice(text: Self.describe(error), isError: true)
                return
            }
            target = inner
        }
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let plan: UploadPlan
        do {
            plan = try await Self.scan(urls)
        } catch {
            notice = Notice(text: Self.describe(error), isError: true)
            return
        }
        // Checked again: walking the files takes a while.
        guard !isLocked(), let config, container == self.container else { return }
        let names = plan.topLevel.prefix(5).joined(separator: ", ") + (plan.topLevel.count > 5 ? " and \(plan.topLevel.count - 5) more" : "")
        var facts: [ConfirmRequest.Fact] = [
            .init("Files", "\(plan.fileCount): \(names)"),
            .init("Total size", ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)),
            .init("Destination", target),
            .init("Container", container ?? "default"),
        ]
        if !plan.skippedLinks.isEmpty { facts.append(.init("Not sent", "\(plan.skippedLinks.count) link or special file(s)")) }
        confirm = ConfirmRequest(
            title: "Upload to \(pod.name)?", message: "Files with the same name are replaced.", verb: "Upload", isDestructive: false,
            cluster: config, namespace: namespace, resource: "pod/\(pod.name)", confirmationText: pod.name, facts: facts,
            action: { [weak self] in self?.upload(plan, from: urls, to: target, container: container) })
    }

    @concurrent private static func scan(_ urls: [URL]) async throws -> UploadPlan { try UploadPlan.scan(urls) }

    private func upload(_ plan: UploadPlan, from urls: [URL], to target: String, container: String?) {
        guard !isLocked(), !isBusy, let worker = podTransfer() else { return }
        transfer = Transfer(title: "Uploading \(plan.fileCount) file\(plan.fileCount == 1 ? "" : "s")", total: plan.totalBytes)
        let object = "pod/\(pod.name)", progress = progressReporter()
        transferTask = Task { [weak self] in
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await worker.upload(plan, to: target, container: container, progress: progress)
                self?.finishUpload("Uploaded \(result.files) file\(result.files == 1 ? "" : "s") to \(target)."
                    + (result.unverifiedFolders > 0 ? " The sizes in \(result.unverifiedFolders) folders were not checked." : ""), isError: false)
                self?.record("Uploaded files", object, "ok: \(result.files) file\(result.files == 1 ? "" : "s") to \(target)")
            } catch is CancellationError {
                self?.finishUpload("Upload cancelled. Some files may already be in the container.", isError: false)
                self?.record("upload", object, "cancelled: to \(target)")
            } catch {
                self?.finishUpload(Self.describe(error), isError: true)
                self?.record("upload", object, "failed: \(plan.fileCount) file\(plan.fileCount == 1 ? "" : "s") to \(target): \(Self.describe(error))")
            }
        }
    }

    private func finishUpload(_ text: String, isError: Bool) {
        transfer = nil
        notice = Notice(text: text, isError: isError)
        if phase == .listed { refresh() }
    }

    // MARK: Progress, cancel

    /// Coalesced to one update per 256 KB, so a fast transfer does not flood the main actor.
    private func progressReporter() -> @Sendable (Int64) -> Void {
        let gate = ProgressGate()
        return { [weak self] bytes in
            guard gate.passes(bytes) else { return }
            Task { @MainActor in
                if let self, self.transfer != nil { self.transfer?.done = max(bytes, self.transfer?.done ?? 0) }
            }
        }
    }

    func cancelTransfer() {
        cancellations += 1
        transferTask?.cancel()
        transferTask = nil
    }

    /// App Lock came on: open panels and questions go, and running transfers stop.
    func lockEngaged() {
        dismissPanel?()
        confirm = nil
        question = nil
        cancelTransfer()
    }

    /// The pane is going away.
    func close() {
        listTask?.cancel()
        cancelTransfer()
    }

    // MARK: Text

    private func record(_ verb: String, _ object: String, _ result: String) {
        activity.record(ActivityEntry(cluster: pod.clusterID, origin: .ui, verb: verb, object: object, result: result, namespace: pod.namespace))
    }

    static func summary(_ result: DownloadResult) -> String {
        var text = "Saved \(result.destination.lastPathComponent)."
        if result.skippedCount > 0 {
            let names = result.skipped.prefix(3).map { "\($0.path) (\($0.reason.rawValue))" }.joined(separator: ", ")
            text += " \(result.skippedCount) not downloaded: \(names)\(result.skippedCount > 3 ? "\u{2026}" : "")"
        }
        return text
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case let e as PodTransferError: e.summary
        case let e as KubeError: e.summary
        case let e as TarError:
            switch e {
            case .truncated: "The download was cut short. Nothing was saved."
            case .tooManyEntries(let limit): "The folder has more than \(limit.formatted()) items. Nothing was saved."
            case .tooLarge: "The download is larger than the size limit. Nothing was saved."
            case .corrupt, .absolutePath, .parentPath, .outsideRequest, .duplicate:
                "The container sent an archive that is damaged or tries to write outside the chosen item. Nothing was saved."
            }
        case let e as LocalFileError:
            switch e {
            case .system(let what, let code): "\(what): \(String(cString: strerror(code)))."
            case .destinationExists(let name): "\u{201C}\(name)\u{201D} already exists."
            case .changedWhileReading(let name): "\u{201C}\(name)\u{201D} changed while it was being read, so the upload stopped."
            case .unsupported(let why): why
            }
        case let e as UploadPlan.Problem:
            switch e {
            case .nothingToSend: "There are no regular files or folders to send. Links are not followed."
            case .duplicateName(let name): "Two chosen items are named \u{201C}\(name)\u{201D}."
            case .badName(let name): "\u{201C}\(name)\u{201D} can't be sent."
            case .tooManyEntries(let limit): "More than \(limit.formatted()) items were chosen."
            }
        case let e as RemotePath.Problem: "That path can't be used (\(String(describing: e)))."
        default: error.localizedDescription
        }
    }
}

/// Lets one report through per step.
private final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Int64 = -1
    func passes(_ bytes: Int64) -> Bool {
        lock.withLock {
            guard last < 0 || bytes - last >= 256 * 1024 else { return false }
            last = bytes
            return true
        }
    }
}
