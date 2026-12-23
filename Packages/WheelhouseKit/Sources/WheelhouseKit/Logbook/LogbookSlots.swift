import Foundation

/// At most ``LogbookLoader/width`` sources in flight per cluster, however many loads run at once (the pane's and any number of
/// `what_changed` calls). A source reads its pages one after another, so this is also the limit of requests.
actor LogbookSlots {
    static let shared = LogbookSlots()

    private struct Waiter { var id: UUID; var continuation: CheckedContinuation<Void, any Error> }
    private var inUse: [ClusterID: Int] = [:]
    private var waiting: [ClusterID: [Waiter]] = [:]

    func acquire(_ cluster: ClusterID) async throws {
        try Task.checkCancellation()
        if inUse[cluster, default: 0] < LogbookLoader.width {
            inUse[cluster, default: 0] += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiting[cluster, default: []].append(Waiter(id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.abandon(cluster, id) }
        }
    }

    /// The slot passes to the longest waiting, if there is one.
    func release(_ cluster: ClusterID) {
        if waiting[cluster]?.isEmpty == false { waiting[cluster]?.removeFirst().continuation.resume() }
        else { inUse[cluster, default: 1] -= 1 }
    }

    private func abandon(_ cluster: ClusterID, _ id: UUID) {
        guard let index = waiting[cluster]?.firstIndex(where: { $0.id == id }) else { return }
        waiting[cluster]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
