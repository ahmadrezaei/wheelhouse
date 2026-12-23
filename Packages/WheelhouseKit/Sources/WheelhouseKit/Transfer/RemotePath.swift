import Foundation

/// A path inside a container. Every path that reaches a command is absolute, normalised and free of NUL, and it is passed as one
/// argument of an argument array, never through a shell.
public enum RemotePath {
    public enum Problem: Error, Equatable, Sendable { case empty, notAbsolute, containsNUL, tooLong }

    public static let maxBytes = 4096

    /// Collapses repeated slashes, `.` and `..` (lexically: `..` above the root stays at the root).
    public static func normalize(_ path: String) throws -> String {
        guard !path.isEmpty else { throw Problem.empty }
        guard !path.utf8.contains(0) else { throw Problem.containsNUL }
        guard path.utf8.first == UInt8(ascii: "/") else { throw Problem.notAbsolute }
        guard path.utf8.count <= maxBytes else { throw Problem.tooLong }
        var parts: [Substring] = []
        // Split on the byte "/" (not the grapheme), so a combining mark after a slash cannot glue the two together.
        for raw in path.utf8.split(separator: UInt8(ascii: "/")) {
            let part = Substring(raw)
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// `directory` + one entry name. The name must be a single component.
    public static func join(_ directory: String, _ name: String) throws -> String {
        guard isEntryName(name) else { throw Problem.empty }
        return try normalize(directory.hasSuffix("/") ? directory + name : directory + "/" + name)
    }

    /// True for a name that can be one entry of a directory.
    public static func isEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(UInt8(ascii: "/")) && !name.utf8.contains(0)
    }

    public static func parent(of path: String) -> String {
        guard let cut = path.utf8.lastIndex(of: UInt8(ascii: "/")), cut != path.utf8.startIndex else { return "/" }
        return String(Substring(path.utf8[..<cut]))
    }

    /// The last component; nil for the root.
    public static func name(of path: String) -> String? {
        path.utf8.split(separator: UInt8(ascii: "/")).last.map { String(Substring($0)) }
    }
}
