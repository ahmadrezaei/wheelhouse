import Foundation

/// The three things a transfer needs from an exec socket, as a seam so tests need no network.
public protocol PodExecSocket: Sendable {
    /// Returns once the frame has been handed to the network: that wait is the upload's back-pressure.
    func send(_ frame: Data) async throws
    /// The next frame. The socket is not read while nobody waits here: that is the download's back-pressure.
    func receive() async throws -> Data
    func close()
    var negotiatedProtocol: String? { get }
    func mapError(_ error: Error) -> KubeError
}

public typealias PodExecOpener = @Sendable (ExecOptions) async throws -> any PodExecSocket

public struct KubePodExecSocket: PodExecSocket {
    let socket: KubeWebSocket

    public func send(_ frame: Data) async throws { try await socket.send(frame) }
    public func receive() async throws -> Data {
        switch try await socket.receive() {
        case .data(let data): data
        case .string(let text): Data(text.utf8)
        @unknown default: Data()
        }
    }
    public func close() { socket.close() }
    public var negotiatedProtocol: String? { socket.negotiatedProtocol }
    public func mapError(_ error: Error) -> KubeError { ExecSession.map(error, socket) }

    public static func opener(client: any KubeClientProtocol, namespace: String, pod: String) -> PodExecOpener {
        { options in
            try await client.prepareStreaming()
            let socket = try client.execWebSocket(namespace: namespace, pod: pod, options: options)
            socket.resume()
            return KubePodExecSocket(socket: socket)
        }
    }
}
