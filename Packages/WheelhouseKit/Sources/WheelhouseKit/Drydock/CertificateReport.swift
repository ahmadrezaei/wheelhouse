import Foundation

public enum CertificateSource: String, Sendable, Hashable, Codable {
    case tlsSecret, certManager, webhookCA, apiServiceCA, missingSecret

    public var title: String {
        switch self {
        case .tlsSecret: "TLS Secret"
        case .certManager: "cert-manager"
        case .webhookCA: "Webhook CA"
        case .apiServiceCA: "APIService CA"
        case .missingSecret: "Missing Secret"
        }
    }
}

/// Status of a certificate at a given time. The order is the order of urgency.
public enum CertificateStatus: Int, Sendable, Comparable {
    case expired, critical, unreadable, warning, good

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var title: String {
        switch self {
        case .expired: "Expired"
        case .critical: "Ends within 7 days"
        case .unreadable: "Not readable"
        case .warning: "Ends within 30 days"
        case .good: "Good"
        }
    }

    public static func of(notAfter: Date, now: Date) -> CertificateStatus {
        let left = notAfter.timeIntervalSince(now)
        if left <= 0 { return .expired }
        if left <= 7 * 86400 { return .critical }
        return left <= 30 * 86400 ? .warning : .good
    }
}

/// An Ingress or Gateway that serves a certificate.
public struct CertificateUse: Sendable, Hashable {
    public var kind: String
    public var namespace: String
    public var name: String
    public var hosts: [String]
    public var label: String { "\(kind) \(namespace)/\(name)" }
}

public struct CertificateEntry: Sendable, Identifiable {
    public var source: CertificateSource
    /// Empty for cluster-scoped objects.
    public var namespace: String
    public var name: String
    public var info: CertificateInfo?
    /// A certificate further down the chain that ends before ``info`` does.
    public var intermediate: CertificateInfo?
    public var problem: String?
    public var usedBy: [CertificateUse]
    /// Hosts of `usedBy` that the DNS names do not cover.
    public var uncoveredHosts: [String]
    /// Hosts that may or may not be covered: the certificate has more names than were read.
    public var unknownHosts: [String] = []

    public init(source: CertificateSource, namespace: String, name: String, info: CertificateInfo? = nil, intermediate: CertificateInfo? = nil,
                problem: String? = nil, usedBy: [CertificateUse] = [], uncoveredHosts: [String] = []) {
        self.source = source
        self.namespace = namespace
        self.name = name
        self.info = info
        self.intermediate = intermediate
        self.problem = problem
        self.usedBy = usedBy
        self.uncoveredHosts = uncoveredHosts
    }

    public var id: String { "\(source.rawValue)|\(namespace)|\(name)" }
    /// When the chain stops working.
    public var endsAt: Date? { [info?.notAfter, intermediate?.notAfter].compactMap { $0 }.min() }
    public func status(now: Date) -> CertificateStatus { endsAt.map { CertificateStatus.of(notAfter: $0, now: now) } ?? .unreadable }
}

public struct CertificateReport: Sendable {
    public var clusterID: ClusterID
    public var entries: [CertificateEntry]
    /// What could not be read, one line each. Any line means the list may be missing certificates.
    public var limitations: [String]
    /// Sources that were read completely, so their saved dates may be replaced.
    public var completeSources: Set<CertificateSource>
    public var generatedAt: Date

    public init(clusterID: ClusterID, entries: [CertificateEntry], limitations: [String], completeSources: Set<CertificateSource>, generatedAt: Date) {
        self.clusterID = clusterID
        self.entries = entries.sorted {
            let a = $0.status(now: generatedAt), b = $1.status(now: generatedAt)
            if a != b { return a < b }
            return ($0.endsAt ?? .distantFuture, $0.namespace, $0.name) < ($1.endsAt ?? .distantFuture, $1.namespace, $1.name)
        }
        self.limitations = limitations
        self.completeSources = completeSources
        self.generatedAt = generatedAt
    }
}

public enum CertificateHosts {
    /// Whether `host` is covered by one of `names`. A wildcard covers exactly one label, and only as the first label.
    public static func covers(_ names: [String], host: String) -> Bool {
        let host = host.lowercased()
        return names.contains { name in
            let name = name.lowercased()
            if name == host { return true }
            guard name.hasPrefix("*."), let dot = host.firstIndex(of: "."), dot != host.startIndex, host[host.startIndex] != "*" else { return false }
            return host[host.index(after: dot)...] == name.dropFirst(2)
        }
    }
}
