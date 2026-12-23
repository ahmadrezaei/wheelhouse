import Foundation

/// Keeps only the `apiserver_requested_deprecated_apis` samples of an API server's `/metrics`, byte by byte, so the rest of a large
/// document is never held. A stream that does not look like Prometheus text at all is an error, not "no deprecated requests".
struct DeprecationMetricFilter {
    static let metric = Array("apiserver_requested_deprecated_apis{".utf8)
    static let lineLimit = 4096
    static let sampleLimit = 2000
    /// Added when the document was cut off, so the caller knows the samples may be incomplete.
    static let truncatedMarker = "# wheelhouse:truncated"

    private var line: [UInt8] = []
    private var overlong = false
    private var kept = Data()
    private var samples = 0
    private var looksLikeMetrics = false
    private var truncated = false

    mutating func consume(_ byte: UInt8) {
        if byte == 0x0A { endLine(); return }
        if line.count < Self.lineLimit { line.append(byte) } else { overlong = true }
    }

    mutating func markTruncated() { truncated = true; line = []; overlong = false }

    private mutating func endLine() {
        defer { line.removeAll(keepingCapacity: true); overlong = false }
        if line.starts(with: "# HELP ".utf8) || line.starts(with: "# TYPE ".utf8) { looksLikeMetrics = true; return }
        guard line.starts(with: Self.metric) else { return }
        looksLikeMetrics = true
        guard !overlong, samples < Self.sampleLimit else { truncated = true; return }
        samples += 1
        kept.append(contentsOf: line)
        kept.append(0x0A)
    }

    mutating func finish() throws -> Data {
        if !line.isEmpty, !truncated { endLine() }
        guard looksLikeMetrics else { throw KubeError.decoding("The API server's metrics could not be read.") }
        if truncated { kept.append(contentsOf: (Self.truncatedMarker + "\n").utf8) }
        return kept
    }
}

/// One `apiserver_requested_deprecated_apis` sample.
public struct DeprecatedAPIRequest: Hashable, Sendable {
    public var group: String
    public var version: String
    public var resource: String
    public var subresource: String
    /// The release that stops serving it; nil when none is planned.
    public var removedRelease: MinorVersion?

    public var apiVersion: String { group.isEmpty ? version : "\(group)/\(version)" }

    public struct Parsed: Sendable, Equatable {
        public var requests: [DeprecatedAPIRequest]
        public var truncated: Bool
        /// Samples of the metric that are not in the expected form.
        public var unreadable = 0
    }

    public static func parse(_ data: Data) -> Parsed {
        var out: [DeprecatedAPIRequest] = []
        var seen: Set<DeprecatedAPIRequest> = []
        var truncated = false
        var unreadable = 0
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line == DeprecationMetricFilter.truncatedMarker[...] { truncated = true; continue }
            switch sample(line) {
            case .request(let request): if seen.insert(request).inserted { out.append(request) }
            case .zero: continue
            case .unreadable: if line.hasPrefix("apiserver_requested_deprecated_apis{") { unreadable += 1 }
            }
        }
        return Parsed(requests: out.sorted { ($0.apiVersion, $0.resource) < ($1.apiVersion, $1.resource) }, truncated: truncated, unreadable: unreadable)
    }

    enum Sample { case request(DeprecatedAPIRequest), zero, unreadable }

    static func parseLine(_ line: some StringProtocol) -> DeprecatedAPIRequest? {
        if case .request(let request) = sample(line) { request } else { nil }
    }

    /// `name{label="value",…} number [timestamp]`. Nil for anything else, and for a zero value.
    private static func sample(_ line: some StringProtocol) -> Sample {
        let prefix = "apiserver_requested_deprecated_apis{"
        guard line.utf8.count <= DeprecationMetricFilter.lineLimit, line.hasPrefix(prefix) else { return .unreadable }
        var labels: [String: String] = [:]
        var it = line.dropFirst(prefix.count).unicodeScalars.makeIterator()
        var c = it.next()
        while let first = c, first != "}" {
            var name = ""
            while let s = c, s != "=" { name.unicodeScalars.append(s); c = it.next() }
            guard c == "=", it.next() == "\"" else { return .unreadable }
            var value = ""
            var closed = false
            while let s = it.next() {
                if s == "\"" { closed = true; break }
                if s == "\\" {
                    guard let escaped = it.next() else { return .unreadable }
                    value.unicodeScalars.append(escaped == "n" ? "\n" : escaped)
                } else { value.unicodeScalars.append(s) }
            }
            guard closed else { return .unreadable }
            labels[name.trimmingCharacters(in: .whitespaces)] = value
            c = it.next()
            if c == "," { c = it.next() } else if c != "}" { return .unreadable }
        }
        guard c == "}" else { return .unreadable }
        var rest = ""
        while let s = it.next() { rest.unicodeScalars.append(s) }
        guard let number = rest.split(separator: " ").first.flatMap({ Double($0) }), number >= 0 else { return .unreadable }
        if number == 0 { return .zero }
        let group = labels["group"] ?? "", version = labels["version"] ?? "", resource = labels["resource"] ?? ""
        guard isName(version), isName(resource), group.isEmpty || isName(group) else { return .unreadable }
        let sub = labels["subresource"] ?? ""
        return .request(DeprecatedAPIRequest(group: group, version: version, resource: resource, subresource: isName(sub) ? sub : "",
                                             removedRelease: labels["removed_release"].flatMap { MinorVersion($0) }))
    }

    private static func isName(_ s: String) -> Bool {
        (1...253).contains(s.utf8.count) && s.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2E || $0 == 0x2D || $0 == 0x2F }
    }
}
