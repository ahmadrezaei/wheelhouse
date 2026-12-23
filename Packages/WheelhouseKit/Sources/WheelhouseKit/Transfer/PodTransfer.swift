import Foundation
import Synchronization

public enum PodTransferError: Error, Equatable, Sendable {
    /// The cluster's settings do not allow this.
    case refused(String)
    /// The image has no such program.
    case toolMissing(String)
    case commandFailed(code: Int?, message: String)
    case connectionLost
    /// The listing afterwards does not show what was sent.
    case verificationFailed([String])
    case isLink(String)
    case nothingDownloaded
    /// The name as listed may not be the name on disk, so nothing is done with it.
    case ambiguousName(String)
    /// An upload whose end could not be observed and could not be checked either.
    case unconfirmed

    public var summary: String {
        switch self {
        case .refused(let why): why
        case .toolMissing(let tool):
            "This container has no “\(tool)” program, so its files can't be read or written this way. You can add a debug container to look into the pod, but it has its own file system, so these files can't be copied through it."
        case .commandFailed(let code, let message):
            message.isEmpty ? "The command in the container failed\(code.map { " (exit \($0))" } ?? "")." : message
        case .connectionLost: "The connection ended before the command finished."
        case .verificationFailed(let names): "The upload finished, but these files do not have the expected size in the container: \(names.prefix(5).joined(separator: ", "))."
        case .isLink(let name): "“\(name)” is a link. Links are not downloaded."
        case .nothingDownloaded: "The container sent no files."
        case .ambiguousName(let name):
            "Wheelhouse can't be sure that “\(name)” is the real name on disk (a name with a line break, for example, is listed wrongly), so it did nothing with it."
        case .unconfirmed: "The upload was sent, but this server can't report when it finishes, and the result could not be checked. Look in the folder before you rely on it."
        }
    }
}

public struct DownloadResult: Sendable, Equatable {
    public var destination: URL
    public var files: Int
    public var bytes: Int64
    public var skipped: [SkippedEntry]
    public var skippedCount: Int
}

public struct UploadResult: Sendable, Equatable {
    public var files: Int
    public var bytes: Int64
    /// Folders beyond the verification cap whose sizes were not checked.
    public var unverifiedFolders: Int
}

/// Lists, downloads and uploads the files of one pod over `exec` without a TTY.
///
/// Unlike ``ExecSession`` nothing here is buffered without limit: every socket read waits for the write to disk before the next one,
/// and every socket send is awaited. Commands are argument arrays; no shell ever sees a path.
public actor PodTransfer {
    static let stderrTail = 1 << 20
    static let listingCap = 8 << 20
    static let verifiedFolders = 100

    private let cluster: @Sendable () async -> ClusterConfig?
    private let open: PodExecOpener
    /// v4 can't end stdin, so `tar` never leaves by itself: how long it gets after the trailer before the socket is closed.
    private let trailerGrace: Duration

    public init(cluster: @escaping @Sendable () async -> ClusterConfig?, open: @escaping PodExecOpener, trailerGrace: Duration = .seconds(3)) {
        self.cluster = cluster
        self.open = open
        self.trailerGrace = trailerGrace
    }

    // MARK: Policy

    /// Checked before every socket, against the cluster's configuration as it is now.
    private func authorize(writing: Bool) async throws {
        guard let config = await cluster() else { throw PodTransferError.refused("This cluster was removed.") }
        if writing, config.readOnly { throw PodTransferError.refused(MutationPolicy.readOnlyReason) }
        if case .refuse(let reason) = MutationPolicy.decide(.exec(interactive: false), cluster: config, origin: nil) {
            throw PodTransferError.refused(reason)
        }
    }

    // MARK: Listing

    public func list(_ path: String, container: String?) async throws -> RemoteListing {
        try await authorize(writing: false)
        var directory = try RemotePath.normalize(path)
        // The trailing slash lists what a linked folder points at, not the link.
        if directory != "/" { directory += "/" }
        let ls = ["ls", "-lAn", "--", directory]
        return try await withLocale(ls) { try await listing($0, container: container) }
    }

    /// C.UTF-8 keeps the date format of C and leaves names that are not ASCII readable. Without `env` the command runs as it is.
    private func withLocale<T>(_ command: [String], _ body: ([String]) async throws -> T) async throws -> T {
        do {
            return try await body(["env", "LC_ALL=C.UTF-8"] + command)
        } catch PodTransferError.toolMissing {
            return try await body(command)
        }
    }

    /// For a name the listing may have got wrong: throws unless exactly `path` exists and is of the listed kind.
    public func confirm(_ path: String, kind: RemoteEntry.Kind, container: String?) async throws {
        try await authorize(writing: false)
        let exact = try RemotePath.normalize(path)
        let refusal = PodTransferError.ambiguousName(RemotePath.name(of: exact) ?? exact)
        var output = Data()
        do {
            try await withLocale(["ls", "-lnd", "--", exact]) { command in
                output = Data()
                try await run(command, container: container) { if output.count < 64 * 1024 { output.append($0) } }
            }
        } catch PodTransferError.commandFailed {
            throw refusal
        }
        let type: Character = switch kind {
        case .directory: "d"
        case .link: "l"
        default: "-"
        }
        guard output.first == type.asciiValue else { throw refusal }
    }

    private func listing(_ command: [String], container: String?) async throws -> RemoteListing {
        var output = Data()
        var cut = false
        var failure: Error?
        do {
            try await run(command, container: container) { chunk in
                if output.count < Self.listingCap { output.append(chunk) } else { cut = true }
            }
        } catch let error as PodTransferError {
            // `ls` exits non-zero when one entry of a folder can't be read; the rest of the listing is still useful.
            guard case .commandFailed = error, !output.isEmpty else { throw error }
            failure = error
        }
        var listing = RemoteListingParser.parse(output)
        if listing.entries.isEmpty, let failure { throw failure }
        if failure != nil { listing.unreadable += 1 }
        if cut { listing.dropped += 1 }
        return listing
    }

    // MARK: Download

    /// Fetches `path` (a file or folder) to `destination`. The archive is unpacked into a private folder and moved into place only
    /// after the command succeeded; on any failure or cancellation nothing is left behind.
    ///
    /// `destination` must not exist, unless `replacing` is given: it is called to get the old item out of the way (the Trash), only
    /// once the new one is complete, and returns where the old item went. If the new one then can't be put there, the old one is
    /// moved back.
    public func download(_ path: String, container: String?, to destination: URL, limits: TransferLimits = TransferLimits(),
                         replacing: (@Sendable (URL) throws -> URL?)? = nil,
                         progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> DownloadResult {
        try await authorize(writing: false)
        let remote = try RemotePath.normalize(path)
        guard let name = RemotePath.name(of: remote) else { throw PodTransferError.refused("Choose a file or a folder inside /.") }
        guard replacing != nil || !SafeFiles.exists(destination) else { throw LocalFileError.destinationExists(destination.lastPathComponent) }
        let staging = try SafeFiles.stagingDirectory(for: destination)
        defer { staging.remove() }

        let extractor = try TarExtractor(staging: staging.url, name: name, limits: limits)
        var reader = TarStreamReader(maxHeaders: limits.maxEntries)
        var reported: Int64 = 0
        try await run(["tar", "cf", "-", "-C", RemotePath.parent(of: remote), "--", "./" + name], container: container) { chunk in
            try reader.feed(chunk, to: extractor)
            if extractor.bytes != reported { reported = extractor.bytes; progress(reported) }
        }
        try reader.finish()
        try Task.checkCancellation()
        let produced = staging.url.appending(path: name)
        guard SafeFiles.exists(produced) else {
            if extractor.skipped.contains(where: { $0.reason == .symbolicLink }) { throw PodTransferError.isLink(name) }
            throw PodTransferError.nothingDownloaded
        }
        var removed = false
        var trashed: URL?
        if let replacing, SafeFiles.exists(destination) {
            do { trashed = try replacing(destination) } catch {
                throw LocalFileError.unsupported("“\(destination.lastPathComponent)” could not be moved to the Trash, so it was not replaced.")
            }
            removed = true
        }
        do {
            try SafeFiles.moveIntoPlace(produced, to: destination)
        } catch {
            guard removed else { throw error }
            if let trashed, (try? SafeFiles.moveIntoPlace(trashed, to: destination)) != nil { throw error }
            let old = destination.lastPathComponent
            throw LocalFileError.unsupported("“\(old)” could not be saved. The item it was replacing is in the Trash as “\(trashed?.lastPathComponent ?? old)”.")
        }
        return DownloadResult(destination: destination, files: extractor.files, bytes: extractor.bytes, skipped: extractor.skipped,
                              skippedCount: extractor.skippedCount)
    }

    // MARK: Upload

    /// Streams `plan` into `directory` with `tar xf -`, then lists the folders again to check the sizes. Files with the same name
    /// are replaced by `tar`.
    public func upload(_ plan: UploadPlan, to directory: String, container: String?,
                       progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> UploadResult {
        try await authorize(writing: true)
        let target = try RemotePath.normalize(directory)
        // False when the socket had to be closed (v4): then only the listing can say that everything arrived.
        let reported = try await run(["tar", "xf", "-", "-C", target], container: container, input: plan, progress: progress) { _ in }
        let (unverified, unchecked) = try await verify(plan, in: target, container: container)
        if !reported, unverified > 0 || unchecked { throw PodTransferError.unconfirmed }
        return UploadResult(files: plan.fileCount, bytes: plan.totalBytes, unverifiedFolders: unverified)
    }

    /// Lists the folders that received something: files must have their size, folders must be there. Returns how many folders were
    /// beyond the cap, and whether some item could not be checked.
    private func verify(_ plan: UploadPlan, in target: String, container: String?) async throws -> (Int, Bool) {
        var folders: [String: [UploadPlan.Item]] = [:]
        for item in plan.items { folders[item.components.dropLast().joined(separator: "/"), default: []].append(item) }
        var wrong: [String] = []
        var unchecked = false
        let ordered = folders.keys.sorted()
        for folder in ordered.prefix(Self.verifiedFolders) {
            try Task.checkCancellation()
            let listed = try await list(folder.isEmpty ? target : try RemotePath.normalize(target + "/" + folder), container: container)
            let found = Dictionary(listed.entries.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            let complete = listed.dropped == 0 && listed.unreadable == 0
            for item in folders[folder] ?? [] {
                guard let name = item.components.last else { continue }
                if let entry = found[name] {
                    if !item.isDirectory, entry.kind != .file || entry.size != item.size { wrong.append(item.path) }
                } else if complete {
                    wrong.append(item.path)
                } else {
                    // A truncated or partly unreadable listing can't prove that an item is missing, nor that it is there.
                    unchecked = true
                }
            }
        }
        if !wrong.isEmpty { throw PodTransferError.verificationFailed(wrong) }
        return (max(0, ordered.count - Self.verifiedFolders), unchecked)
    }

    // MARK: One command

    /// Runs one command to its end. Throws unless the server reported success; `output` has already seen the data by then.
    /// Returns false only for an upload whose socket was closed because v4 gives `tar` no way to finish.
    @discardableResult
    private func run(_ command: [String], container: String?, input: UploadPlan? = nil,
                     progress: @escaping @Sendable (Int64) -> Void = { _ in }, output: (Data) throws -> Void) async throws -> Bool {
        try Task.checkCancellation()
        let socket = try await open(ExecOptions(container: container, command: command, tty: false, stdin: input != nil))
        defer { socket.close() }
        var status: ExecStatus?
        var errors = Data()
        var errorsTrimmed = false
        var receiveError: Error?

        let grace = trailerGrace
        /// True once the whole archive was sent and the socket was then closed by this side.
        let closedAfterTrailer = Mutex(false)
        let sender: Task<Void, Error>? = input.map { plan in
            Task {
                try await Self.send(plan, over: socket, progress: progress)
                guard socket.negotiatedProtocol != "v5.channel.k8s.io" else { return }
                try await Task.sleep(for: grace)
                closedAfterTrailer.withLock { $0 = true }
                socket.close()
            }
        }
        var closer: Task<Void, Never>?
        defer { sender?.cancel(); closer?.cancel() }

        try await withTaskCancellationHandler {
            while true {
                let message: Data
                do { message = try await socket.receive() } catch {
                    receiveError = error
                    break
                }
                try Task.checkCancellation()
                guard let frame = ChannelFrame.decode(message) else { continue }
                switch frame.channel {
                case ExecChannel.stdout:
                    if !frame.payload.isEmpty { try output(frame.payload) }
                case ExecChannel.stderr:
                    errors.append(frame.payload)
                    if errors.count > Self.stderrTail { errors = Data(errors.suffix(Self.stderrTail)); errorsTrimmed = true }
                case ExecChannel.status:
                    status = ExecStatus.parse(frame.payload) ?? ExecStatus(outcome: .failure(reason: nil), message: nil)
                    sender?.cancel()
                    // The server closes after the status; do not wait for ever if it does not.
                    closer = Task { if (try? await Task.sleep(for: .seconds(2))) != nil { socket.close() } }
                default: break
                }
            }
        } onCancel: {
            sender?.cancel()
            socket.close()
        }
        try Task.checkCancellation()

        // A local problem while reading the files closed the socket: that is the real error.
        sender?.cancel()
        socket.close()   // fails a send that is still waiting
        var sendError: Error?
        if let sender, case .failure(let error) = await sender.result { sendError = error }
        if let local = sendError as? LocalFileError { throw local }

        guard let status else {
            if closedAfterTrailer.withLock({ $0 }) {
                // No exit status will come, so anything `tar` complained about counts: an old file of the same size would pass the
                // listing. A trimmed stderr may have lost the complaint.
                if errorsTrimmed || Self.isComplaint(errors) { throw PodTransferError.commandFailed(code: nil, message: Self.clean(errors)) }
                return false
            }
            if let receiveError { throw socket.mapError(receiveError) }
            throw PodTransferError.connectionLost
        }
        // A send that failed after `tar` had read the trailer and left is not a failure; an upload is checked by listing afterwards.
        if status.outcome == .success { return true }
        throw Self.failure(status, command: command, stderr: errors)
    }

    /// Sends the archive, then ends stdin. Both BusyBox and GNU `tar` read until stdin is closed, so on v5 the close frame is what
    /// makes them finish.
    private static func send(_ plan: UploadPlan, over socket: any PodExecSocket, progress: @Sendable (Int64) -> Void) async throws {
        var stream = UploadStream(plan)
        defer { stream.close() }
        do {
            while let chunk = try stream.nextChunk() {
                try Task.checkCancellation()
                try await socket.send(ChannelFrame.stdin(chunk).encoded())
                progress(stream.sentBytes)
            }
            if socket.negotiatedProtocol == "v5.channel.k8s.io" {
                try await socket.send(ChannelFrame.closeStdin.encoded())
            }
        } catch let error as LocalFileError {
            socket.close()
            throw error
        }
    }

    /// runc says `exec: "ls": executable file not found in $PATH`, crun "executable file `ls` not found in $PATH".
    static func saysMissingExecutable(_ message: String) -> Bool {
        message.range(of: "executable file( `[^`]*`)? not found", options: .regularExpression) != nil
    }

    static func failure(_ status: ExecStatus, command: [String], stderr: Data) -> PodTransferError {
        let message = status.message ?? ""
        let tool = command.first ?? ""
        if status.exitCode == 126 || status.exitCode == 127 || saysMissingExecutable(message)
            || (message.contains("exec:") && message.contains("no such file or directory")) {
            return .toolMissing(tool)
        }
        let text = clean(stderr)
        return .commandFailed(code: status.exitCode, message: text.isEmpty ? message : text)
    }

    /// Whether `tar` said anything beyond the warnings known to leave the files intact.
    static func isComplaint(_ stderr: Data) -> Bool {
        String(decoding: stderr, as: UTF8.self).split(whereSeparator: \.isNewline)
            .contains { !$0.hasPrefix("tar: Ignoring unknown extended header keyword") }
    }

    /// The tail of stderr, without control characters: it is the container's text.
    private static func clean(_ stderr: Data) -> String {
        let text = String(decoding: stderr.suffix(2_000), as: UTF8.self)
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
