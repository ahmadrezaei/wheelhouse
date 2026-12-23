import Foundation
@testable import WheelhouseKit

/// A scripted exec socket: a queue of server frames, a log of client frames, no network.
final class FakeExecSocket: PodExecSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private var sentFrames: [Data] = []
    let negotiatedProtocol: String?
    /// Called for every frame the client sends.
    var onSend: (@Sendable (Data, FakeExecSocket) -> Void)?

    struct Closed: Error {}

    init(protocol: String? = "v5.channel.k8s.io", frames: [Data] = []) {
        negotiatedProtocol = `protocol`
        queue = frames
    }

    var sent: [Data] { lock.withLock { sentFrames } }
    var isClosed: Bool { lock.withLock { closed } }

    func push(_ frame: Data) {
        let waiting: CheckedContinuation<Data, Error>? = lock.withLock {
            if let w = waiter { waiter = nil; return w }
            queue.append(frame)
            return nil
        }
        waiting?.resume(returning: frame)
    }

    func send(_ frame: Data) async throws {
        if isClosed { throw Closed() }
        lock.withLock { sentFrames.append(frame) }
        onSend?(frame, self)
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<Data, Error>? = lock.withLock {
                if !queue.isEmpty { return .success(queue.removeFirst()) }
                if closed { return .failure(Closed()) }
                waiter = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func close() {
        let waiting: CheckedContinuation<Data, Error>? = lock.withLock {
            closed = true
            let w = waiter
            waiter = nil
            return w
        }
        waiting?.resume(throwing: Closed())
    }

    func mapError(_ error: Error) -> KubeError { .unreachable(cause: "socket closed") }

    static func stdout(_ data: Data) -> Data { ChannelFrame(channel: ExecChannel.stdout, payload: data).encoded() }
    static func stderr(_ text: String) -> Data { ChannelFrame(channel: ExecChannel.stderr, payload: Data(text.utf8)).encoded() }
    static var success: Data { ChannelFrame(channel: ExecChannel.status, payload: Data(#"{"status":"Success"}"#.utf8)).encoded() }
    static func exit(_ code: Int) -> Data {
        let json = #"{"status":"Failure","reason":"NonZeroExitCode","message":"command terminated","details":{"causes":[{"reason":"ExitCode","message":"\#(code)"}]}}"#
        return ChannelFrame(channel: ExecChannel.status, payload: Data(json.utf8)).encoded()
    }
    static func failure(_ message: String) -> Data {
        let json = try! JSONSerialization.data(withJSONObject: ["status": "Failure", "reason": "InternalError", "message": message])
        return ChannelFrame(channel: ExecChannel.status, payload: json).encoded()
    }

    /// Splits an archive into stdout frames of `size` bytes, followed by success.
    static func archive(_ data: Data, chunk size: Int = 700, end: Data = success) -> [Data] {
        stride(from: 0, to: data.count, by: size).map { stdout(data[$0..<min($0 + size, data.count)]) } + [end]
    }
}

/// Records every socket a transfer opens.
final class FakeOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [ExecOptions] = []
    private let make: @Sendable (ExecOptions, Int) -> FakeExecSocket
    private var made: [FakeExecSocket] = []

    init(_ make: @escaping @Sendable (ExecOptions, Int) -> FakeExecSocket) { self.make = make }

    var commands: [[String]] { lock.withLock { opened.map(\.command) } }
    var options: [ExecOptions] { lock.withLock { opened } }
    var sockets: [FakeExecSocket] { lock.withLock { made } }

    var open: PodExecOpener {
        { options in
            self.lock.withLock {
                let socket = self.make(options, self.opened.count)
                self.opened.append(options)
                self.made.append(socket)
                return socket
            }
        }
    }
}

/// Builds tar archives byte by byte, including hostile ones.
struct TarBuilder {
    var data = Data()

    mutating func add(_ name: String, type: Character = "0", content: Data = Data(), size: Int64? = nil, mode: Int = 0o755, link: String = "") {
        var header = TarFormat.header(path: name, size: size ?? Int64(content.count), mode: mode, mtime: 0, typeFlag: type)
        if !link.isEmpty {
            var last = [UInt8](header.suffix(512))
            for (i, byte) in link.utf8.enumerated() { last[157 + i] = byte }
            Self.sign(&last)
            header.replaceSubrange((header.count - 512)..., with: last)
        }
        data.append(header)
        data.append(content)
        data.append(Data(count: TarFormat.padding(for: Int64(content.count))))
    }

    static func sign(_ header: inout [UInt8]) {
        let sum = String(TarFormat.checksum(header), radix: 8)
        let field = Array((String(repeating: "0", count: max(0, 6 - sum.count)) + sum).utf8) + [0, 32]
        for (i, byte) in field.enumerated() { header[148 + i] = byte }
    }

    var finished: Data { data + TarFormat.trailer(after: Int64(data.count)) }
}

func transferCluster(readOnly: Bool = false, allowExec: Bool = false, environment: ClusterEnvironment = .development) -> ClusterConfig {
    var config = ClusterConfig(name: "test", server: URL(string: "https://127.0.0.1:6443")!)
    config.readOnly = readOnly
    config.allowExecInReadOnly = allowExec
    config.environment = environment
    return config
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "wh-transfer-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
