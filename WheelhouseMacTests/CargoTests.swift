import AppKit
import Foundation
import Testing
import WheelhouseKit
@testable import WheelhouseMac

@Suite(.serialized) @MainActor struct CargoTests {
    private let pod = ResourceRef(clusterID: "c", kind: .pod, namespace: "default", name: "web")

    @Test func foldersSortFirst() {
        let entries = [RemoteEntry(name: "b", kind: .file, size: 1), RemoteEntry(name: "a", kind: .file, size: 9), RemoteEntry(name: "z", kind: .directory)]
        #expect(CargoTable.Coordinator.sorted(entries, by: "name", ascending: true).map(\.name) == ["z", "a", "b"])
        #expect(CargoTable.Coordinator.sorted(entries, by: "name", ascending: false).map(\.name) == ["z", "b", "a"])
        #expect(CargoTable.Coordinator.sorted(entries, by: "size", ascending: true).map(\.name) == ["z", "b", "a"])
    }

    @Test func keepBothPicksAFreeName() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "wh-cargo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appending(path: "a.log"))
        try Data().write(to: folder.appending(path: "a 2.log"))
        #expect(CargoModel.unused(folder.appending(path: "a.log")).lastPathComponent == "a 3.log")
    }

    @Test func messagesAreReadable() {
        #expect(CargoModel.describe(TarError.parentPath("../x")).contains("Nothing was saved"))
        #expect(CargoModel.describe(PodTransferError.toolMissing("tar")).contains("debug container"))
    }

    @Test func entryPointsFollowTheExecRule() {
        var config = ClusterConfig(name: "t", server: URL(string: "https://127.0.0.1:6443")!)
        #expect(config.allowsPodFiles)
        config.readOnly = true
        #expect(!config.allowsPodFiles)
        config.allowExecInReadOnly = true
        #expect(config.allowsPodFiles)
    }

    @Test func aPaneRouterOpensPodFiles() {
        let router = AppRouter()
        var opened: [ResourceRef] = []
        router.browseFiles(pod)          // no pane: nothing happens
        router.podFilesOpener = { opened.append($0) }
        router.browseFiles(pod)
        #expect(opened == [pod])
    }

    @Test func debugContainerConfirmationFollowsThePolicy() throws {
        var config = ClusterConfig(name: "t", server: URL(string: "https://127.0.0.1:6443")!)
        config.environment = .production
        let model = DebugContainerModel(pod: pod, defaults: try #require(UserDefaults(suiteName: "wh-debug-tests")))
        model.requestConfirmation(config: config, client: DemoKubeClient(config: config))
        let request = try #require(model.confirm)
        #expect(request.requiresTyping)
        #expect(request.confirmationText == "web")
        #expect(request.dryRun != nil)
        #expect(request.message.contains("can't remove a debug container"))
        config.readOnly = true
        config.allowExecInReadOnly = true
        #expect(request.refusal(live: config) == MutationPolicy.readOnlyReason)
        model.image = "not an image"
        model.confirm = nil
        model.requestConfirmation(config: config, client: DemoKubeClient(config: config))
        #expect(model.confirm == nil)
    }

    // MARK: The pane, over fake sockets

    private func pane(activity: InMemoryActivityLog = InMemoryActivityLog(), socket: @escaping @Sendable (ExecOptions) -> ScriptedExecSocket) throws -> (CargoModel, ClusterRegistry, ClusterConfig, SocketLog) {
        let registry = ClusterRegistry(credentials: InMemoryCredentialStore(), metadata: InMemoryMetadataStore(),
                                       defaults: try #require(UserDefaults(suiteName: "wh-cargo-\(UUID().uuidString)")))
        let config = ClusterConfig(name: "t", server: URL(string: "https://127.0.0.1:6443")!)
        try registry.add(config, secrets: ClusterSecrets())
        let ref = PodFilesRef(pod: ResourceRef(clusterID: config.id, kind: .pod, namespace: "default", name: "web"), container: "app")
        let model = CargoModel(ref: ref, registry: registry, activity: activity)
        let log = SocketLog()
        model.makeTransfer = {
            PodTransfer(cluster: { await MainActor.run { registry.config(for: config.id) } }, open: { options in
                let made = socket(options)
                log.add(options, made)
                return made
            })
        }
        return (model, registry, config, log)
    }

    private nonisolated static let listing = "-rw-r--r-- 1 0 0 3 Jan  5 10:30 a\n"

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    private func file() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "wh-cargo-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: url)
        return url
    }

    @Test func readOnlySwitchedOnWhileThePaneIsOpen() async throws {
        let (model, registry, config, log) = try pane { _ in ScriptedExecSocket(listing: Self.listing) }
        model.connect()
        try await until { model.phase == .listed }
        // With the upload confirmation on screen.
        await model.prepareUpload([try file()])
        let request = try #require(model.confirm)
        var changed = config
        changed.readOnly = true
        try registry.update(changed)
        #expect(request.refusal(live: registry.config(for: config.id)) == MutationPolicy.readOnlyReason)
        #expect(!model.canUpload)
        let before = log.commands.count
        try await request.action()      // even run anyway, nothing is sent
        try await until { model.notice != nil && !model.isBusy }
        #expect(model.notice?.text == MutationPolicy.readOnlyReason)
        #expect(log.commands.count == before)
        model.refresh()
        try await until { model.phase == .failed(MutationPolicy.readOnlyReason) }
        #expect(log.commands.count == before)
    }

    @Test func changingTheContainerStopsTheTransfer() async throws {
        let (model, _, _, log) = try pane { options in ScriptedExecSocket(listing: options.command.contains("tar") ? nil : Self.listing) }
        model.connect()
        try await until { model.phase == .listed }
        let folder = FileManager.default.temporaryDirectory.appending(path: "wh-cargo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model.download(model.listing.entries, into: folder)
        try await until { log.commands.contains { $0.contains("tar") } }
        model.select(container: "sidecar")
        try await until { !model.isBusy && model.notice != nil }
        #expect(log.sockets.first { $0.0.command.contains("tar") }?.1.isClosed == true)
        #expect(log.sockets.filter { $0.0.command.contains("tar") }.allSatisfy { $0.0.container == "app" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func nothingTakesEffectWhileLocked() async throws {
        let (model, _, _, log) = try pane { _ in ScriptedExecSocket(listing: Self.listing) }
        model.connect()
        try await until { model.phase == .listed }
        await model.prepareUpload([try file()])
        let request = try #require(model.confirm)
        var panelClosed = false
        model.dismissPanel = { panelClosed = true }
        model.isLocked = { true }
        model.lockEngaged()
        #expect(panelClosed && model.confirm == nil)
        let before = log.commands.count
        try await request.action()
        model.download(model.listing.entries, into: FileManager.default.temporaryDirectory)
        await model.prepareUpload([try file()])
        #expect(!model.isBusy && model.confirm == nil && log.commands.count == before)

        let debug = DebugContainerModel(pod: pod, defaults: try #require(UserDefaults(suiteName: "wh-debug-tests")))
        debug.isLocked = { true }
        let config = ClusterConfig(name: "t", server: URL(string: "https://127.0.0.1:6443")!)
        debug.requestConfirmation(config: config, client: DemoKubeClient(config: config))
        #expect(debug.confirm == nil)
    }

    @Test func aSharedNameIsNeverActedOn() async throws {
        let (model, _, _, log) = try pane { _ in ScriptedExecSocket(listing: Self.listing + Self.listing) }
        model.connect()
        try await until { model.phase == .listed }
        let before = log.commands.count
        model.download(model.listing.entries, into: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        try await until { model.notice != nil && !model.isBusy }
        #expect(model.notice?.isError == true)
        #expect(log.commands.count == before)
    }

    @Test func onlyAVerifiedUploadIsLoggedAsUploaded() async throws {
        let source = try file()
        let line = "-rw-r--r-- 1 0 0 3 Jan  5 10:30 \(source.lastPathComponent)\n"
        let activity = InMemoryActivityLog()
        let (model, _, _, _) = try pane(activity: activity) { options in ScriptedExecSocket(listing: options.command.contains("tar") ? "" : line) }
        model.connect()
        try await until { model.phase == .listed }
        await model.prepareUpload([source])
        let request = try #require(model.confirm)
        #expect(activity.entries.isEmpty)
        try await request.action()
        try await until { !activity.entries.isEmpty }
        let entry = try #require(activity.entries.last)
        #expect(entry.verb == "Uploaded files" && entry.object == "pod/web" && entry.result == "ok: 1 file to /")
    }

    @Test func everyDraggedRowKeepsItsPromise() throws {
        let entries = (0..<300).map { RemoteEntry(name: "f\($0)", kind: .file, size: 1, modified: "", mode: "-rw-r--r--", linkTarget: nil) }
        let view = CargoTable(path: "/", entries: entries, canUpload: false, onSelect: { _ in }, onOpen: { _ in }, onDownload: { _ in }, onDrop: { _, _ in },
                              promise: { entry, destination in CargoModel.PendingDownload(path: "/" + entry.name, destination: destination, kind: entry.kind) },
                              fetch: { _ in })
        let coordinator = view.makeCoordinator()
        coordinator.apply(view)
        let table = NSTableView()
        let providers = (0..<300).compactMap { coordinator.tableView(table, pasteboardWriterForRow: $0) as? NSFilePromiseProvider }
        #expect(providers.count == 300)
        #expect(providers.allSatisfy { $0.delegate != nil })
    }

    @Test func raisingTheLimitNeverOverflows() {
        #expect(CargoModel.raised(.max / 2, by: 64) == .max)
    }
}

/// Answers a listing at once; with no listing it stays silent until closed.
final class ScriptedExecSocket: PodExecSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    /// Like a server, a scripted answer ends with the connection closing; without one the socket stays open.
    private let ends: Bool
    struct Closed: Error {}

    init(listing: String?) {
        ends = listing != nil
        if let listing {
            frames = [ChannelFrame(channel: ExecChannel.stdout, payload: Data(listing.utf8)).encoded(),
                      ChannelFrame(channel: ExecChannel.status, payload: Data(#"{"status":"Success"}"#.utf8)).encoded()]
        }
    }

    var isClosed: Bool { lock.withLock { closed } }
    var negotiatedProtocol: String? { "v5.channel.k8s.io" }
    func send(_ frame: Data) async throws {}
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<Data, Error>? = lock.withLock {
                if !frames.isEmpty { return .success(frames.removeFirst()) }
                if closed || ends { return .failure(Closed()) }
                waiter = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }
    func close() {
        let waiting: CheckedContinuation<Data, Error>? = lock.withLock {
            closed = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(throwing: Closed())
    }
    func mapError(_ error: Error) -> KubeError { .unreachable(cause: "closed") }
}

final class SocketLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(ExecOptions, ScriptedExecSocket)] = []
    func add(_ options: ExecOptions, _ socket: ScriptedExecSocket) { lock.withLock { stored.append((options, socket)) } }
    var sockets: [(ExecOptions, ScriptedExecSocket)] { lock.withLock { stored } }
    var commands: [[String]] { sockets.map(\.0.command) }
}
