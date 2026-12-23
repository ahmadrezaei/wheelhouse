import Foundation

/// The rows of a namespace comparison: objects matched by kind and name.
public struct SpyglassRow: Sendable, Identifiable {
    public enum Status: String, Sendable, CaseIterable {
        case different = "Different", onlyLeft = "Only left", onlyRight = "Only right", same = "Same"
        /// The other side could not be read, so nothing can be said about it.
        case notCompared = "Not compared"
    }

    public var kind: SpyglassKind
    public var name: String
    public var status: Status
    public var summary: String
    public var left: SpyglassDocument?
    public var right: SpyglassDocument?
    /// Why the row could not be compared.
    public var note: String?
    public var id: String { "\(kind.rawValue)/\(name)" }

    public init(kind: SpyglassKind, name: String, status: Status, summary: String, left: SpyglassDocument?, right: SpyglassDocument?, note: String? = nil) {
        self.kind = kind
        self.name = name
        self.status = status
        self.summary = summary
        self.left = left
        self.right = right
        self.note = note
    }

    @concurrent
    public static func rows(left: SpyglassSide, right: SpyglassSide, options: SpyglassOptions) async -> [SpyglassRow] {
        var out: [SpyglassRow] = []
        for kind in SpyglassKind.allCases {
            if Task.isCancelled { return out }
            let l = left.objects[kind] ?? [:], r = right.objects[kind] ?? [:]
            var names = Set(l.keys).union(r.keys)
            if kind == .helmRelease { names.formUnion(left.unreadableReleases.keys); names.formUnion(right.unreadableReleases.keys) }
            for name in names.sorted() {
                let a = l[name], b = r[name]
                let status: Status
                if let a, let b {
                    status = SpyglassDocument.same(a, b, options: options) ? .same : .different
                } else if a != nil {
                    status = missing(kind, name, on: right) ? .notCompared : .onlyLeft
                } else if b != nil {
                    status = missing(kind, name, on: left) ? .notCompared : .onlyRight
                } else {
                    status = .notCompared
                }
                let note = status == .notCompared ? explanation(kind, name, left: left, right: right, hasLeft: a != nil, hasRight: b != nil) : nil
                out.append(SpyglassRow(kind: kind, name: name, status: status, summary: SpyglassDocument.summary(a, b, options: options),
                                       left: a, right: b, note: note))
            }
        }
        return out
    }

    /// Whether "this side does not have it" cannot be claimed.
    private static func missing(_ kind: SpyglassKind, _ name: String, on side: SpyglassSide) -> Bool {
        reason(kind, name, on: side) != nil
    }

    private static func reason(_ kind: SpyglassKind, _ name: String, on side: SpyglassSide) -> String? {
        if let failure = side.failures[kind] { return failure }
        if kind == .helmRelease, let failure = side.unreadableReleases[name] { return failure }
        if side.truncated.contains(kind) { return "Only part of the list was read" }
        if side.namespaceUnverified, side.isEmpty { return "The namespace could not be checked and nothing was found in it" }
        return nil
    }

    private static func explanation(_ kind: SpyglassKind, _ name: String, left: SpyglassSide, right: SpyglassSide,
                                    hasLeft: Bool, hasRight: Bool) -> String {
        if !hasLeft, !hasRight {
            return "Neither side could be read: \(reason(kind, name, on: left) ?? reason(kind, name, on: right) ?? "")"
        }
        return "The other side could not be read: \((hasLeft ? reason(kind, name, on: right) : reason(kind, name, on: left)) ?? "")"
    }
}
