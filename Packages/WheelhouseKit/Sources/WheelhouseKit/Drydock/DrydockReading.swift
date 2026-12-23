import Foundation

/// The reading rules every Drydock loader shares: pages of 500 with a hard cap, at most four requests in flight, and errors turned
/// into short sentences that never carry response content.
public enum DrydockReading {
    public static let pageLimit = 500
    public static let maxInFlight = 4

    public struct Page<T: Sendable>: Sendable {
        public var items: [T]
        /// The cap cut the list: there are more objects than were read.
        public var truncated: Bool
    }

    /// Lists `kind`, keeping only what `keep` returns of each object, so a page's raw content is dropped as soon as it is read.
    static func pages<T: Sendable>(_ kind: ResourceKind, client: any KubeClientProtocol, namespace: String? = nil, fieldSelector: String? = nil,
                                   cap: Int, keep: (JSONValue) -> T?) async throws -> Page<T> {
        var out: [T] = []
        var seen = 0
        var token: String?
        var repeated = false
        repeat {
            try Task.checkCancellation()
            var options = ListOptions(fieldSelector: fieldSelector, limit: pageLimit)
            options.continueToken = token
            let list = try await client.listRaw(kind, namespace: namespace, options: options)
            // An answer without `items` is not an empty list.
            guard let items = list["items"]?.arrayValue else { throw KubeError.decoding("The list has no items.") }
            seen += items.count
            out += items.compactMap(keep)
            let next = list.value(at: "metadata.continue")?.stringValue
            repeated = next?.isEmpty == false && next == token
            token = next?.isEmpty == false ? next : nil
        } while token != nil && !repeated && seen < cap
        return Page(items: out, truncated: token != nil)
    }

    static func pages(_ kind: ResourceKind, client: any KubeClientProtocol, namespace: String? = nil, cap: Int) async throws -> Page<JSONValue> {
        try await pages(kind, client: client, namespace: namespace, cap: cap) { $0 }
    }

    /// Runs `work` over `items`, at most ``maxInFlight`` at once, in order of the input.
    static func bounded<I: Sendable, O: Sendable>(_ items: [I], limit: Int = maxInFlight, _ work: @escaping @Sendable (I) async -> O) async -> [O] {
        var results: [Int: O] = [:]
        await withTaskGroup(of: (Int, O).self) { group in
            var next = 0
            func launch() {
                guard next < items.count, !Task.isCancelled else { return }
                let index = next, item = items[next]
                next += 1
                group.addTask { (index, await work(item)) }
            }
            for _ in 0..<min(limit, items.count) { launch() }
            while let (index, out) = await group.next() {
                results[index] = out
                launch()
            }
        }
        return items.indices.compactMap { results[$0] }
    }

    /// `work`, cancelled and reported as timed out after `limit`.
    static func withDeadline<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(for: limit)
                throw KubeError.unreachable(cause: "Timed out")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw KubeError.cancelled }
            return first
        }
    }

    /// Why something could not be read, without any server text that might quote object content.
    public static func reason(_ error: Error) -> String {
        guard let kube = error as? KubeError else { return "The request failed." }
        switch kube {
        case .forbidden: return "Not permitted."
        case .unauthorized: return "Sign-in failed."
        case .notFound: return "The cluster does not serve it."
        case .decoding: return "The answer could not be read."
        case .unsupported(let text): return text
        case .unreachable(let cause): return "Not reachable (\(cause))."
        case .server(let status): return "The server answered \(status.code ?? 500)."
        case .cancelled: return "Cancelled."
        default: return "The request failed."
        }
    }
}

extension ResourceKind {
    /// Kinds Drydock reads that the built-in table does not hold.
    static let validatingWebhookConfiguration = ResourceKind.custom(group: "admissionregistration.k8s.io", version: "v1", kind: "ValidatingWebhookConfiguration",
                                                                    plural: "validatingwebhookconfigurations", namespaced: false)
    static let mutatingWebhookConfiguration = ResourceKind.custom(group: "admissionregistration.k8s.io", version: "v1", kind: "MutatingWebhookConfiguration",
                                                                  plural: "mutatingwebhookconfigurations", namespaced: false)
    static let apiService = ResourceKind.custom(group: "apiregistration.k8s.io", version: "v1", kind: "APIService", plural: "apiservices", namespaced: false)
}
