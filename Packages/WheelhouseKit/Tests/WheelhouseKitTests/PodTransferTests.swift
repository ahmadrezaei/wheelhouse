import Foundation
import Testing
import WheelhouseUI
@testable import WheelhouseKit

@Suite(.timeLimit(.minutes(1))) struct PodTransferTests {
    private func transfer(_ opener: FakeOpener, cluster: ClusterConfig = transferCluster()) -> PodTransfer {
        PodTransfer(cluster: { cluster }, open: opener.open, trailerGrace: .milliseconds(50))
    }

    private func archive(_ content: String = "hello", name: String = "f.txt") -> Data {
        var tar = TarBuilder()
        tar.add(name, content: Data(content.utf8))
        return tar.finished
    }

    private func leftovers(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    // MARK: Listing

    @Test func listsThroughEnvWithArgumentArrays() async throws {
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.stdout(Data("-rw-r--r-- 1 0 0 3 Jan  5 10:30 a\n".utf8)), FakeExecSocket.success]) }
        let listing = try await transfer(opener).list("/var/../tmp/$(reboot);x", container: "app")
        #expect(listing.entries.map(\.name) == ["a"])
        #expect(opener.commands == [["env", "LC_ALL=C.UTF-8", "ls", "-lAn", "--", "/tmp/$(reboot);x/"]])
        let options = try #require(opener.options.first)
        #expect(!options.tty && !options.stdin && options.container == "app")
        #expect(opener.sockets[0].isClosed)
    }

    @Test func fallsBackWithoutEnv() async throws {
        let opener = FakeOpener { _, index in
            FakeExecSocket(frames: index == 0 ? [FakeExecSocket.failure(#"OCI runtime exec failed: exec: "env": executable file not found in $PATH"#)] : [FakeExecSocket.success])
        }
        _ = try await transfer(opener).list("/", container: nil)
        #expect(opener.commands.last == ["ls", "-lAn", "--", "/"])
    }

    @Test func partialListingIsKept_emptyFailureThrows() async throws {
        let line = FakeExecSocket.stdout(Data("-rw-r--r-- 1 0 0 3 Jan  5 10:30 a\n".utf8))
        let partial = FakeOpener { _, _ in FakeExecSocket(frames: [line, FakeExecSocket.stderr("ls: cannot access b"), FakeExecSocket.exit(1)]) }
        let listing = try await transfer(partial).list("/x", container: nil)
        #expect(listing.entries.count == 1 && listing.unreadable == 1)
        let empty = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.stderr("ls: /x: Permission denied\u{1B}[2J\n"), FakeExecSocket.exit(2)]) }
        await #expect(throws: PodTransferError.commandFailed(code: 2, message: "ls: /x: Permission denied[2J")) { try await self.transfer(empty).list("/x", container: nil) }
    }

    // MARK: Policy

    @Test func readOnlyClustersOpenNoSocket() async throws {
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.success]) }
        let folder = try temporaryFolder()
        try Data("a".utf8).write(to: folder.appending(path: "a"))
        let plan = try UploadPlan.scan([folder.appending(path: "a")])
        let refused = transfer(opener, cluster: transferCluster(readOnly: true))
        await #expect(throws: PodTransferError.refused(MutationPolicy.readOnlyReason)) { try await refused.list("/", container: nil) }
        await #expect(throws: PodTransferError.self) { try await refused.download("/a", container: nil, to: folder.appending(path: "out")) }
        await #expect(throws: PodTransferError.self) { try await refused.upload(plan, to: "/tmp", container: nil) }
        // Exec allowed: reading works, uploading still does not.
        let allowed = transfer(opener, cluster: transferCluster(readOnly: true, allowExec: true))
        await #expect(throws: PodTransferError.refused(MutationPolicy.readOnlyReason)) { try await allowed.upload(plan, to: "/tmp", container: nil) }
        #expect(opener.commands.isEmpty)
        _ = try await allowed.list("/", container: nil)
        #expect(opener.commands.count == 1)
        let gone = PodTransfer(cluster: { nil }, open: opener.open)
        await #expect(throws: PodTransferError.self) { try await gone.list("/", container: nil) }
    }

    @Test @MainActor func confirmationPolicy() {
        let production = transferCluster(environment: .production)
        let browse = ConfirmRequest.exec(title: "t", message: "m", verb: "Browse", cluster: production, namespace: "n", resource: "pod/x", confirmationText: "x", action: {})
        #expect(browse.requestClass == .exec(interactive: false))
        #expect(browse.requiresTyping)
        #expect(browse.refusal(live: transferCluster(readOnly: true)) == MutationPolicy.readOnlyReason)
        #expect(browse.refusal(live: transferCluster(readOnly: true, allowExec: true)) == nil)
        // Uploads and debug containers are ordinary mutations: always refused on a read-only cluster, typed on Production.
        let upload = ConfirmRequest(title: "t", message: "m", verb: "Upload", cluster: production, resource: "pod/x", confirmationText: "x", action: {})
        #expect(upload.requiresTyping)
        #expect(upload.refusal(live: transferCluster(readOnly: true, allowExec: true)) == MutationPolicy.readOnlyReason)
    }

    // MARK: Download

    @Test func downloadsAndMovesIntoPlace() async throws {
        let folder = try temporaryFolder()
        let data = archive(String(repeating: "z", count: 5000))
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(data)) }
        let destination = folder.appending(path: "renamed.txt")
        let result = try await transfer(opener).download("/etc/app/f.txt", container: nil, to: destination)
        #expect(result.files == 1 && result.bytes == 5000)
        #expect(try Data(contentsOf: destination).count == 5000)
        #expect(try leftovers(folder) == ["renamed.txt"])
        #expect(opener.commands == [["tar", "cf", "-", "-C", "/etc/app", "--", "./f.txt"]])
    }

    @Test func neverOverwrites() async throws {
        let folder = try temporaryFolder()
        let destination = folder.appending(path: "f.txt")
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: folder.appending(path: "nowhere"))
        let opener = FakeOpener { _, _ in FakeExecSocket() }
        await #expect(throws: LocalFileError.destinationExists("f.txt")) { try await self.transfer(opener).download("/f.txt", container: nil, to: destination) }
        #expect(opener.commands.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "nowhere").path))
    }

    @Test(arguments: [0, 1, 2, 3]) func failuresLeaveNothingBehind(kind: Int) async throws {
        let folder = try temporaryFolder()
        let data = archive()
        var hostile = TarBuilder()
        hostile.add("f.txt", content: Data("ok".utf8))
        hostile.add("../evil", content: Data("x".utf8))
        let frames: [Data] = switch kind {
        case 0: FakeExecSocket.archive(data, end: FakeExecSocket.exit(1))          // non-zero after all data
        case 1: Array(FakeExecSocket.archive(data).dropLast())                     // socket closes without a status
        case 2: [FakeExecSocket.stdout(data.prefix(600)), FakeExecSocket.success]  // truncated archive
        default: FakeExecSocket.archive(hostile.finished)
        }
        let opener = FakeOpener { _, _ in
            let socket = FakeExecSocket(frames: frames)
            if kind == 1 { Task { try? await Task.sleep(for: .milliseconds(50)); socket.close() } }
            return socket
        }
        await #expect(throws: (any Error).self) { try await self.transfer(opener).download("/f.txt", container: nil, to: folder.appending(path: "f.txt")) }
        #expect(try leftovers(folder).isEmpty)
    }

    @Test func aLinkIsReported() async throws {
        let folder = try temporaryFolder()
        var tar = TarBuilder()
        tar.add("conf", type: "2", link: "/etc/shadow")
        let data = tar.finished
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(data)) }
        await #expect(throws: PodTransferError.isLink("conf")) { try await self.transfer(opener).download("/conf", container: nil, to: folder.appending(path: "conf")) }
        #expect(try leftovers(folder).isEmpty)
    }

    @Test func missingTar() async throws {
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.exit(127)]) }
        let folder = try temporaryFolder()
        await #expect(throws: PodTransferError.toolMissing("tar")) { try await self.transfer(opener).download("/a", container: nil, to: folder.appending(path: "a")) }
        #expect(PodTransferError.toolMissing("tar").summary.contains("debug container"))
    }

    @Test func cancellationClosesTheSocketAndRemovesTemporaryFiles() async throws {
        let folder = try temporaryFolder()
        let data = archive(String(repeating: "z", count: 5000))
        // The first bytes arrive, then the stream stalls.
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.stdout(data.prefix(2000))]) }
        let transfer = transfer(opener)
        let task = Task { try await transfer.download("/f.txt", container: nil, to: folder.appending(path: "f.txt")) }
        while try opener.sockets.isEmpty || leftovers(folder).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(opener.sockets.first?.isClosed == true)
        #expect(try leftovers(folder).isEmpty)
    }

    // MARK: Upload

    private func uploadOpener(sizes: String, protocol: String = "v5.channel.k8s.io") -> FakeOpener {
        FakeOpener { options, _ in
            let socket = FakeExecSocket(protocol: `protocol`)
            if options.stdin {
                socket.onSend = { frame, socket in
                    if frame == ChannelFrame.closeStdin.encoded() { socket.push(FakeExecSocket.success) }
                }
            } else {
                socket.push(FakeExecSocket.stdout(Data(sizes.utf8)))
                socket.push(FakeExecSocket.success)
            }
            return socket
        }
    }

    private func plan(bytes: Int) throws -> UploadPlan {
        let folder = try temporaryFolder()
        try Data(repeating: 1, count: bytes).write(to: folder.appending(path: "a"))
        return try UploadPlan.scan([folder.appending(path: "a")])
    }

    @Test func uploadsClosesStdinAndVerifies() async throws {
        let opener = uploadOpener(sizes: "-rw-r--r-- 1 0 0 100000 Jan  5 10:30 a\n")
        let result = try await transfer(opener).upload(try plan(bytes: 100_000), to: "/tmp/in", container: "c")
        #expect(result.files == 1 && result.bytes == 100_000 && result.unverifiedFolders == 0)
        #expect(opener.commands.first == ["tar", "xf", "-", "-C", "/tmp/in"])
        let sent = opener.sockets[0].sent
        #expect(sent.last == ChannelFrame.closeStdin.encoded())
        #expect(sent.dropLast().allSatisfy { $0.first == ExecChannel.stdin })
        #expect((sent.dropLast().reduce(0) { $0 + $1.count - 1 }) % TarFormat.record == 0)
    }

    @Test func aWrongSizeAfterwardsIsAFailure() async throws {
        let opener = uploadOpener(sizes: "-rw-r--r-- 1 0 0 5 Jan  5 10:30 a\n")
        await #expect(throws: PodTransferError.verificationFailed(["a"])) { try await self.transfer(opener).upload(try self.plan(bytes: 10), to: "/tmp", container: nil) }
    }

    @Test func anEarlyTarFailureStopsTheUpload() async throws {
        let opener = FakeOpener { _, _ in
            let socket = FakeExecSocket()
            socket.onSend = { _, socket in
                if socket.sent.count == 1 {
                    socket.push(FakeExecSocket.stderr("tar: /tmp: Read-only file system\n"))
                    socket.push(FakeExecSocket.exit(2))
                    socket.close()
                }
            }
            return socket
        }
        await #expect(throws: PodTransferError.commandFailed(code: 2, message: "tar: /tmp: Read-only file system")) {
            try await self.transfer(opener).upload(try self.plan(bytes: 500_000), to: "/tmp", container: nil)
        }
    }

    /// A v4 server with a `tar` that, as the real ones do without EOF, never exits.
    private func v4Opener(listing: String) -> FakeOpener {
        FakeOpener { options, _ in
            let socket = FakeExecSocket(protocol: "v4.channel.k8s.io")
            if !options.stdin {
                socket.push(FakeExecSocket.stdout(Data(listing.utf8)))
                socket.push(FakeExecSocket.success)
            }
            return socket
        }
    }

    @Test func v4ClosesAfterTheTrailerAndTheListingDecides() async throws {
        let opener = v4Opener(listing: "-rw-r--r-- 1 0 0 10 Jan  5 10:30 a\n")
        let result = try await transfer(opener).upload(try plan(bytes: 10), to: "/tmp", container: nil)
        #expect(result.files == 1)
        #expect(opener.sockets[0].isClosed)
        #expect(!opener.sockets[0].sent.contains(ChannelFrame.closeStdin.encoded()))
        #expect(opener.commands.count == 2)
    }

    @Test func v4WithAShortOrMissingFileFails() async throws {
        for listing in ["-rw-r--r-- 1 0 0 4 Jan  5 10:30 a\n", ""] {
            let opener = v4Opener(listing: listing)
            await #expect(throws: PodTransferError.verificationFailed(["a"])) { try await self.transfer(opener).upload(try self.plan(bytes: 10), to: "/tmp", container: nil) }
        }
        // A listing that can't be read in full proves nothing, so no success is claimed.
        let opener = v4Opener(listing: "garbage\n")
        await #expect(throws: PodTransferError.unconfirmed) { try await self.transfer(opener).upload(try self.plan(bytes: 10), to: "/tmp", container: nil) }
    }

    /// The old file has the same size, so the listing alone would call this a success.
    @Test func v4FailsOnAComplaintFromTar() async throws {
        func opener(_ stderr: String) -> FakeOpener {
            FakeOpener { options, _ in
                let socket = FakeExecSocket(protocol: "v4.channel.k8s.io")
                if options.stdin {
                    socket.push(FakeExecSocket.stderr(stderr))
                } else {
                    socket.push(FakeExecSocket.stdout(Data("-rw-r--r-- 1 0 0 10 Jan  5 10:30 a\n".utf8)))
                    socket.push(FakeExecSocket.success)
                }
                return socket
            }
        }
        let denied = "tar: a: Cannot open: Permission denied"
        await #expect(throws: PodTransferError.commandFailed(code: nil, message: denied)) {
            try await self.transfer(opener(denied + "\n")).upload(try self.plan(bytes: 10), to: "/tmp", container: nil)
        }
        let harmless = "tar: Ignoring unknown extended header keyword 'LIBARCHIVE.xattr.com.apple.provenance'\n"
        _ = try await transfer(opener(harmless + harmless)).upload(try plan(bytes: 10), to: "/tmp", container: nil)
        await #expect(throws: PodTransferError.self) {
            try await self.transfer(opener(harmless + denied)).upload(try self.plan(bytes: 10), to: "/tmp", container: nil)
        }
    }

    @Test func aFailedMoveAfterTrashingPutsTheOldItemBack() async throws {
        let folder = try temporaryFolder()
        let destination = folder.appending(path: "f.txt")
        try Data("old".utf8).write(to: destination)
        let log = TrashLog()
        let working = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(self.archive("new"))) }
        // The unpacked item disappears between the trashing and the move.
        await #expect(throws: LocalFileError.self) {
            try await self.transfer(working).download("/f.txt", container: nil, to: destination, replacing: { url in
                let trashed = try log.trash(url)
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(".wheelhouse-download-") {
                    try FileManager.default.removeItem(at: folder.appending(path: name))
                }
                return trashed
            })
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")

        // Something else took the place: the old item stays in the Trash, and the error says under which name.
        do {
            _ = try await transfer(working).download("/f.txt", container: nil, to: destination, replacing: { url in
                let trashed = try log.trash(url)
                try Data("other".utf8).write(to: url)
                return trashed
            })
            Issue.record("expected a failure")
        } catch LocalFileError.unsupported(let why) {
            #expect(why.contains("in the Trash as “trashed-f.txt”"))
        }
        #expect(try String(contentsOf: folder.appending(path: "trashed-f.txt"), encoding: .utf8) == "old")
    }

    // MARK: Review fixes

    @Test func replacingHappensOnlyAfterTheDownloadSucceeded() async throws {
        let folder = try temporaryFolder()
        let destination = folder.appending(path: "f.txt")
        try Data("old".utf8).write(to: destination)
        let trashed = TrashLog()
        let failing = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(self.archive("new"), end: FakeExecSocket.exit(1))) }
        await #expect(throws: PodTransferError.self) {
            try await self.transfer(failing).download("/f.txt", container: nil, to: destination, replacing: trashed.trash)
        }
        #expect(trashed.urls.isEmpty)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
        let working = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(self.archive("new"))) }
        _ = try await transfer(working).download("/f.txt", container: nil, to: destination, replacing: trashed.trash)
        #expect(trashed.urls == [destination])
        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
    }

    @Test(arguments: ["@list", "-Cevil", "-x"]) func namesBsdtarWouldMisread(name: String) async throws {
        let folder = try temporaryFolder()
        let data = archive("x", name: "./" + name)
        let opener = FakeOpener { _, _ in FakeExecSocket(frames: FakeExecSocket.archive(data)) }
        _ = try await transfer(opener).download("/d/" + name, container: nil, to: folder.appending(path: "out"))
        #expect(opener.commands.first?.suffix(2) == ["--", "./" + name])
    }

    /// bsdtar is the hardest reader of these names; check it really takes them.
    @Test func theSystemTarTakesDotSlashNames() throws {
        let folder = try temporaryFolder()
        for name in ["@list", "-Cevil"] {
            try Data("x".utf8).write(to: folder.appending(path: name))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["cf", folder.appending(path: "out.tar").path, "-C", folder.path, "--", "./" + name]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }

    @Test(arguments: [
        #"OCI runtime exec failed: exec failed: unable to start container process: exec: "ls": executable file not found in $PATH: unknown"#,
        "executable file `ls` not found in $PATH: No such file or directory",
    ]) func missingProgramWording(message: String) {
        #expect(PodTransfer.saysMissingExecutable(message))
        let status = ExecStatus(outcome: .failure(reason: "InternalError"), message: message)
        #expect(PodTransfer.failure(status, command: ["ls"], stderr: Data()) == .toolMissing("ls"))
    }

    @Test func aDoubtfulNameIsLookedUpExactly() async throws {
        let found = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.stdout(Data("-rw-r--r-- 1 0 0 3 Jan  5 10:30 /d/a?b\n".utf8)), FakeExecSocket.success]) }
        try await transfer(found).confirm("/d/a?b", kind: .file, container: nil)
        #expect(found.commands == [["env", "LC_ALL=C.UTF-8", "ls", "-lnd", "--", "/d/a?b"]])
        await #expect(throws: PodTransferError.ambiguousName("a?b")) { try await self.transfer(found).confirm("/d/a?b", kind: .directory, container: nil) }
        let missing = FakeOpener { _, _ in FakeExecSocket(frames: [FakeExecSocket.stderr("No such file"), FakeExecSocket.exit(1)]) }
        await #expect(throws: PodTransferError.ambiguousName("new")) { try await self.transfer(missing).confirm("/d/new", kind: .file, container: nil) }
    }
}

final class TrashLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URL] = []
    var urls: [URL] { lock.withLock { stored } }
    var trash: @Sendable (URL) throws -> URL? {
        { url in
            self.lock.withLock { self.stored.append(url) }
            let trashed = url.deletingLastPathComponent().appending(path: "trashed-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trashed)
            return trashed
        }
    }
}

@Suite struct DebugContainerTests {
    private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    @Test(arguments: ["busybox:1.37", "busybox", "ghcr.io/org/tool:v1.2-rc_1", "localhost:5000/a/b", "registry.local/x@sha256:" + String(repeating: "a", count: 64), "nicolaka/netshoot"])
    func validImages(image: String) { #expect(DebugContainer.imageProblem(image) == nil) }

    @Test(arguments: ["", " busybox", "busybox\n", "Busybox", "busybox:", "a b", "-x", "https://x/y", "busybox;rm -rf /", "x@sha256:abc", String(repeating: "a", count: 600)])
    func invalidImages(image: String) { #expect(DebugContainer.imageProblem(image) != nil) }

    @Test func patch() throws {
        let spec = DebugContainerSpec(target: "app", profile: .restricted, limit: .quarterHour)
        let body = DebugContainer.patch(spec, name: "wh-debug-abcde")
        #expect(body.contentType == "application/strategic-merge-patch+json")
        let list = try #require(body.body.value(at: "spec.ephemeralContainers")?.arrayValue)
        #expect(list.count == 1)
        let c = list[0]
        #expect(c["name"]?.stringValue == "wh-debug-abcde")
        #expect(c["targetContainerName"]?.stringValue == "app")
        #expect(c["imagePullPolicy"]?.stringValue == "IfNotPresent")
        #expect(c["stdin"] == nil && c["tty"] == nil)
        #expect(c["command"]?.arrayValue?.compactMap(\.stringValue) == ["/bin/sh", "-c", "trap 'exit 0' TERM INT; sleep 900 & wait $!"])
        #expect(c.value(at: "securityContext.runAsUser")?.intValue == 65532)
        #expect(c.value(at: "securityContext.privileged") == nil)
        let plain = DebugContainer.patch(DebugContainerSpec(), name: "n").body.value(at: "spec.ephemeralContainers")?.arrayValue?[0]
        #expect(plain?["securityContext"] == nil && plain?["targetContainerName"] == nil)
        let name = DebugContainer.newName()
        #expect(name.hasPrefix("wh-debug-") && name.count == 14)
    }

    @Test func eligibility() throws {
        #expect(DebugContainer.ineligibility(of: try json(#"{"metadata":{},"status":{"phase":"Running"}}"#)) == nil)
        #expect(DebugContainer.ineligibility(of: try json(#"{"metadata":{"annotations":{"kubernetes.io/config.mirror":"h"}}}"#))?.contains("static") == true)
        #expect(DebugContainer.ineligibility(of: try json(#"{"metadata":{"ownerReferences":[{"kind":"Node"}]}}"#)) != nil)
        #expect(DebugContainer.ineligibility(of: try json(#"{"status":{"phase":"Succeeded"}}"#))?.contains("finished") == true)
        #expect(DebugContainer.dryRunHint("violates PodSecurity \"restricted:latest\"", profile: .standard) != nil)
        #expect(DebugContainer.dryRunHint("violates PodSecurity \"restricted:latest\"", profile: .restricted) == nil)
    }

    private func pod(_ state: String) throws -> JSONValue { try json(#"{"status":{"ephemeralContainerStatuses":[{"name":"d","state":\#(state)}]}}"#) }

    @Test func states() throws {
        #expect(DebugContainer.state(of: try pod(#"{"running":{}}"#), container: "d") == .running)
        #expect(DebugContainer.state(of: try pod(#"{"waiting":{"reason":"ErrImagePull","message":"not found"}}"#), container: "d") == .waiting(detail: "ErrImagePull: not found"))
        #expect(DebugContainer.state(of: try json("{}"), container: "d") == .waiting(detail: nil))
        let noShell = try pod(#"{"terminated":{"reason":"StartError","exitCode":128,"message":"exec: \"/bin/sh\": stat /bin/sh: no such file or directory"}}"#)
        let crun = try pod(#"{"waiting":{"reason":"RunContainerError","message":"executable file `/bin/sh` not found in $PATH"}}"#)
        guard case .failed(let other) = DebugContainer.state(of: crun, container: "d") else { Issue.record("expected failure"); return }
        #expect(other.contains("no /bin/sh"))
        guard case .failed(let why) = DebugContainer.state(of: noShell, container: "d") else { Issue.record("expected failure"); return }
        #expect(why.contains("no /bin/sh"))
    }

    @Test func waiting() async throws {
        let running = try pod(#"{"running":{}}"#)
        let pulling = try pod(#"{"waiting":{"reason":"ImagePullBackOff","message":"back-off"}}"#)
        #expect(try await DebugContainer.waitUntilRunning(container: "d", fetch: { running }, pause: {}) == .running)
        #expect(try await DebugContainer.waitUntilRunning(container: "d", attempts: 3, fetch: { pulling }, pause: {}) == .timedOut(lastDetail: "ImagePullBackOff: back-off"))
        await #expect(throws: KubeError.self) {
            try await DebugContainer.waitUntilRunning(container: "d", fetch: { throw KubeError.notFound(message: "gone") }, pause: {})
        }
        let cancelled = Task { try await DebugContainer.waitUntilRunning(container: "d", fetch: { pulling }) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func aPodSecurityRefusalShowsTheServersWordsAndTheHint() async throws {
        let body = #"{"kind":"Status","apiVersion":"v1","metadata":{},"status":"Failure","message":"pods \"web\" is forbidden: violates PodSecurity \"restricted:latest\": allowPrivilegeEscalation != false (container \"wh-debug-abcde\" must set securityContext.allowPrivilegeEscalation=false)","reason":"Forbidden","details":{"name":"web","kind":"pods"},"code":403}"#
        let refusal = Status.decodeError(code: 403, body: Data(body.utf8))
        let client = RecordingClient()
        client.patchHandler = { _ in throw refusal }
        let patch = DebugContainer.patch(DebugContainerSpec(), name: "wh-debug-abcde")
        let shown = try #require(await DebugContainer.dryRun(client: client, pod: "web", namespace: "n", patch: patch, profile: .standard))
        #expect(shown.contains("violates PodSecurity"))
        #expect(shown.contains("Restricted access profile"))
        #expect(client.mutations == [.init(verb: "patch", dryRun: true)])
        #expect(await DebugContainer.dryRun(client: RecordingClient(), pod: "web", namespace: "n", patch: patch, profile: .standard) == nil)
    }

    @Test func imageHistory() throws {
        let defaults = try #require(UserDefaults(suiteName: "wh-debug-\(UUID().uuidString)"))
        for i in 0..<10 { DebugImageHistory.remember("img:\(i)", defaults) }
        DebugImageHistory.remember("img:5", defaults)
        DebugImageHistory.remember("not an image", defaults)
        #expect(DebugImageHistory.recent(defaults).first == "img:5")
        #expect(DebugImageHistory.recent(defaults).count == DebugImageHistory.limit)
    }
}
