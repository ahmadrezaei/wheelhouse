import Foundation
import Observation
import WheelhouseKit

/// The two sides of one comparison. One run at a time: the view starts it in a `.task`, so changing a side or closing the pane
/// cancels the reads.
@MainActor @Observable
final class SpyglassModel {
    enum ObjectSide: Equatable { case found(SpyglassDocument), absent, failed(String) }
    enum Phase: Equatable { case idle, loading, loaded }

    private(set) var phase: Phase = .idle
    private(set) var left = SpyglassSide()
    private(set) var right = SpyglassSide()
    private(set) var rows: [SpyglassRow] = []
    private(set) var leftObject: ObjectSide?
    private(set) var rightObject: ObjectSide?
    /// Which namespace read the sides come from, 0 before one finished; the rows are computed for one of these and one set of switches.
    private(set) var generation = 0
    /// The switches the rows on screen were computed with, so a diff never uses others.
    private(set) var comparedOptions = SpyglassOptions()
    @ObservationIgnored private var run = 0

    /// Whether the scope says enough to read anything.
    static func isComplete(_ scope: SpyglassScope) -> Bool {
        guard scope.right != nil else { return false }
        if scope.object?.kind.namespaced == false { return true }
        return !(scope.leftNamespace ?? "").isEmpty && !(scope.rightNamespace ?? "").isEmpty
    }

    /// Reads both sides. A namespace comparison is then finished by ``compare(options:)``.
    func load(_ scope: SpyglassScope, registry: ClusterRegistry) async {
        run += 1
        let mine = run
        generation = 0
        guard Self.isComplete(scope), let rightID = scope.right else { phase = .idle; return }
        phase = .loading
        rows = []
        leftObject = nil
        rightObject = nil
        // Two namespaces of one cluster share its four requests.
        let width = scope.left == rightID ? SpyglassLoader.maxInFlight / 2 : SpyglassLoader.maxInFlight
        let a = registry.session(for: scope.left).map { SpyglassLoader(client: $0.client, cluster: scope.left, width: width) }
        let b = registry.session(for: rightID).map { SpyglassLoader(client: $0.client, cluster: rightID, width: width) }
        if let object = scope.object {
            async let l = Self.read(object, namespace: scope.leftNamespace, with: a)
            async let r = Self.read(object, namespace: scope.rightNamespace, with: b)
            let (first, second) = await (l, r)
            guard !Task.isCancelled, mine == run else { return }
            leftObject = first
            rightObject = second
            phase = .loaded
        } else {
            async let l = Self.read(scope.leftNamespace ?? "", with: a)
            async let r = Self.read(scope.rightNamespace ?? "", with: b)
            let (first, second) = await (l, r)
            guard !Task.isCancelled, mine == run else { return }
            left = first
            right = second
            generation = mine
        }
    }

    /// The rows for the sides that were read, with these switches.
    func compare(options: SpyglassOptions) async {
        let mine = generation
        guard mine != 0 else { return }
        let computed = await SpyglassRow.rows(left: left, right: right, options: options)
        guard !Task.isCancelled, mine == run else { return }
        rows = computed
        comparedOptions = options
        phase = .loaded
    }

    private static let gone = "This cluster is no longer configured"

    private nonisolated static func read(_ namespace: String, with loader: SpyglassLoader?) async -> SpyglassSide {
        guard let loader else { return .unread(await gone) }
        return await loader.side(namespace)
    }

    private nonisolated static func read(_ ref: ResourceRef, namespace: String?, with loader: SpyglassLoader?) async -> ObjectSide {
        guard let loader else { return .failed(await gone) }
        do {
            guard let document = try await loader.object(ref.kind, name: ref.name, namespace: namespace) else { return .absent }
            return .found(document)
        } catch {
            return .failed(SpyglassLoader.reason(error))
        }
    }

    /// The namespace table's filter: "Only differences" keeps what differs and what could not be compared.
    static func visible(_ rows: [SpyglassRow], onlyDifferences: Bool, search: String) -> [SpyglassRow] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return rows.filter { row in
            (!onlyDifferences || row.status != .same)
                && (query.isEmpty || row.name.localizedCaseInsensitiveContains(query) || row.kind.title.localizedCaseInsensitiveContains(query))
        }
    }

    /// "Secret: Not permitted" lines for a side that could be read only in part.
    static func notices(_ side: SpyglassSide) -> [String] {
        if let failure = side.failure { return ["Nothing could be read: \(failure)"] }
        var out = side.namespaceUnverified ? ["The namespace could not be checked (not permitted or unreachable)"] : []
        out += SpyglassKind.allCases.compactMap { kind in side.failures[kind].map { "\(kind.title) not read: \($0)" } }
        out += SpyglassKind.allCases.filter(side.truncated.contains).map { "\($0.title): only part of the list is shown (limit reached)" }
        out += side.unreadableReleases.keys.sorted().map { "Release \($0) could not be read: \(side.unreadableReleases[$0] ?? "")" }
        return out
    }
}
