import Foundation
import Synchronization

// Live `telemetry` (M15): two read-only documents that are not API objects. Both are read with a size cap and only through GET; the
// request is built by `makeRequest`, so the development safety gate and the transport rules hold as for every other read.

extension LiveKubeClient {
    static let nodeStatsByteLimit = 8 * 1024 * 1024
    static let metricsByteLimit = 64 * 1024 * 1024
    static let metricsDeadline: Duration = .seconds(20)
    static let nodeStatsDeadline: Duration = .seconds(10)

    /// A node name as the API server accepts it: a DNS subdomain. Anything else never becomes part of a URL.
    static func isNodeName(_ name: String) -> Bool {
        name.utf8.count <= 253 && !name.isEmpty && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { ProxyTarget.isDNSLabel(String($0)) }
    }

    public nonisolated func telemetry(_ request: ClusterTelemetry) async throws -> Data {
        try await telemetry(request, metricsDeadline: Self.metricsDeadline, nodeStatsDeadline: Self.nodeStatsDeadline)
    }

    /// The deadlines are for the whole answer. The request's own timeout only limits silence, so a server that trickles would hold
    /// the read for ever.
    nonisolated func telemetry(_ request: ClusterTelemetry, metricsDeadline: Duration, nodeStatsDeadline: Duration) async throws -> Data {
        switch request {
        case .nodeStatsSummary(let node):
            guard Self.isNodeName(node) else { throw KubeError.invalid(message: "Not a valid node name.", causes: []) }
            var urlRequest = try makeRequest(path: "/api/v1/nodes/\(node)/proxy/stats/summary", timeout: 10)
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            return try await streamed(urlRequest, deadline: nodeStatsDeadline) { bytes, expired in
                var data = Data()
                do {
                    for try await byte in bytes {
                        data.append(byte)
                        if data.count > Self.nodeStatsByteLimit { throw KubeError.decoding("The node statistics are larger than 8 MB.") }
                    }
                } catch {
                    throw expired() ? KubeError.unreachable(cause: "Timed out") : error
                }
                if expired() { throw KubeError.unreachable(cause: "Timed out") }
                return data
            }
        case .deprecatedAPIRequests:
            var urlRequest = try makeRequest(path: "/metrics", timeout: 20)
            urlRequest.setValue("text/plain", forHTTPHeaderField: "Accept")
            return try await streamed(urlRequest, deadline: metricsDeadline) { bytes, expired in
                var filter = DeprecationMetricFilter()
                var count = 0
                do {
                    for try await byte in bytes {
                        filter.consume(byte)
                        count += 1
                        if count >= Self.metricsByteLimit { filter.markTruncated(); break }
                        if count & 0xFFFF == 0, expired() { break }
                    }
                } catch {
                    guard expired() || (error as? URLError)?.code == .timedOut else { throw error }
                    filter.markTruncated()
                }
                if expired() { filter.markTruncated() }
                return try filter.finish()
            }
        }
    }

    /// Sends through `withAuthorization` (exec credentials, one retry on 401) and hands the body stream to `read`.
    private nonisolated func streamed(_ request: URLRequest, deadline: Duration,
                                      _ read: (URLSession.AsyncBytes, () -> Bool) async throws -> Data) async throws -> Data {
        let end = ContinuousClock.now.advanced(by: deadline)
        // A failure before the first response may be a TLS or connection problem; after it, a dropped stream.
        let responded = Mutex(false)
        do {
            return try await withAuthorization(request) { authorized in
                let (bytes, response) = try await session.bytes(for: authorized)
                defer { bytes.task.cancel() }
                responded.withLock { $0 = true }
                guard let http = response as? HTTPURLResponse else { throw KubeError.decoding("Not an HTTP response") }
                // Cancels the transfer at the deadline, also while no byte arrives.
                let watchdog = Task {
                    try await Task.sleep(until: end, clock: .continuous)
                    bytes.task.cancel()
                }
                defer { watchdog.cancel() }
                guard (200..<300).contains(http.statusCode) else {
                    var body = Data()
                    // Cut off or not, the status is what counts.
                    do { for try await b in bytes { body.append(b); if body.count > 8192 { break } } } catch {}
                    throw Status.decodeError(code: http.statusCode, body: body)
                }
                return try await read(bytes, { ContinuousClock.now >= end })
            }
        } catch { throw mapTransportError(error, responseReceived: responded.withLock { $0 }) }
    }
}
