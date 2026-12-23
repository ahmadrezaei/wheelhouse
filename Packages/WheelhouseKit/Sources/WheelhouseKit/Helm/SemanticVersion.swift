import Foundation

/// A chart version as Helm writes it (Semantic Versioning 2.0): `v1.2.3-rc.1+build.5`.
///
/// Ordering follows the specification: core numbers, then a pre-release is lower than its release, identifiers compare
/// numerically when both are numbers, and build metadata is ignored. A leading `v` and a missing minor or patch are accepted,
/// because repositories publish both.
public struct SemanticVersion: Sendable, Hashable, Comparable {
    public var major: Int
    public var minor: Int
    public var patch: Int
    /// Dot-separated pre-release identifiers; empty for a release.
    public var prerelease: [String]

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init?(_ text: String) {
        guard text.utf8.count <= 256 else { return nil }
        var s = Substring(text)
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        if let plus = s.firstIndex(of: "+") {
            guard Self.identifiers(s[s.index(after: plus)...]) != nil else { return nil }
            s = s[..<plus]
        }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            guard let ids = Self.identifiers(s[s.index(after: dash)...]) else { return nil }
            pre = ids
            s = s[..<dash]
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard Self.isNumber(part), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
        prerelease = pre
    }

    private static func isNumber(_ s: Substring) -> Bool { !s.isEmpty && s.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }

    private static func identifiers(_ s: Substring) -> [String]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { c in (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 }
        }
        return allowed ? parts.map(String.init) : nil
    }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) { return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
        if a.prerelease.isEmpty { return false }
        if b.prerelease.isEmpty { return true }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (isNumber(x[...]), isNumber(y[...])) {
            case (true, true):
                // Compared as text of equal significance, so a number too long for Int still orders.
                let l = x.drop { $0 == "0" }, r = y.drop { $0 == "0" }
                if l == r { continue }
                return l.count != r.count ? l.count < r.count : l < r
            case (true, false): return true
            case (false, true): return false
            case (false, false): return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }
}
