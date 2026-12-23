import Foundation

/// One line of `ls -lAn`.
public struct RemoteEntry: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable { case file, directory, link, other }

    public var name: String
    public var kind: Kind
    /// Bytes; 0 for devices.
    public var size: Int64
    /// The date as `ls` printed it (the container's clock and format).
    public var modified: String
    /// `-rw-r--r--`
    public var mode: String
    public var linkTarget: String?

    public enum Doubt: Hashable, Sendable {
        /// The name may not be exact: check that it exists before acting on it.
        case unsure
        /// More than one line gave this name: there is no way to tell which is which, so nothing is done with it.
        case shared
    }
    public var doubt: Doubt?
    public var id: String { name }

    public init(name: String, kind: Kind, size: Int64 = 0, modified: String = "", mode: String = "", linkTarget: String? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
        self.mode = mode
        self.linkTarget = linkTarget
    }
}

public struct RemoteListing: Sendable, Equatable {
    public var entries: [RemoteEntry]
    /// Lines that could not be read (including names that are not valid UTF-8).
    public var unreadable: Int
    /// Entries beyond the cap, not shown.
    public var dropped: Int
    public init(entries: [RemoteEntry] = [], unreadable: Int = 0, dropped: Int = 0) {
        self.entries = entries
        self.unreadable = unreadable
        self.dropped = dropped
    }
}

/// Reads the output of `ls -lAn` as GNU coreutils, BusyBox and toybox print it. The text comes from the container, so it is data only:
/// a name is only ever used as one argument of a later command, after ``RemotePath/isEntryName(_:)``.
public enum RemoteListingParser {
    public static let maxEntries = 5_000

    public static func parse(_ data: Data, limit: Int = maxEntries) -> RemoteListing {
        var listing = RemoteListing()
        var seen: [String: Int] = [:]
        /// The entry of the line before, if it was one: a following line that does not parse may be the rest of its name.
        var previous: Int?
        for raw in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            func unreadable() {
                listing.unreadable += 1
                if let previous, listing.entries[previous].doubt == nil { listing.entries[previous].doubt = .unsure }
            }
            guard let line = String(bytes: raw, encoding: .utf8) else { unreadable(); continue }
            if line.hasPrefix("total ") { continue }
            guard var entry = entry(line) else { unreadable(); continue }
            if entry.name == "." || entry.name == ".." { previous = nil; continue }
            guard RemotePath.isEntryName(entry.name) else { unreadable(); continue }
            if let first = seen[entry.name] {
                listing.entries[first].doubt = .shared
                listing.unreadable += 1
                previous = nil
                continue
            }
            if listing.entries.count >= limit { listing.dropped += 1; previous = nil; continue }
            // BusyBox prints "?" for a line break and other bytes it won't show.
            if entry.name.contains("?") || entry.linkTarget?.contains(" -> ") == true { entry.doubt = .unsure }
            seen[entry.name] = listing.entries.count
            previous = listing.entries.count
            listing.entries.append(entry)
        }
        return listing
    }

    static func entry(_ line: String) -> RemoteEntry? {
        var rest = Substring(line)
        func skipSpaces() { while rest.first == " " { rest.removeFirst() } }
        func word() -> Substring? {
            skipSpaces()
            guard !rest.isEmpty else { return nil }
            let end = rest.firstIndex(of: " ") ?? rest.endIndex
            let out = rest[..<end]
            rest = rest[end...]
            return out
        }

        guard let modeWord = word(), (10...11).contains(modeWord.count), let first = modeWord.first, "-dlbcps?".contains(first),
              modeWord.dropFirst().prefix(9).allSatisfy({ "rwxsStT-".contains($0) }) else { return nil }
        // Link count, owner and group (numeric with -n).
        guard let links = word(), UInt64(links) != nil, word() != nil, word() != nil, var sizeWord = word() else { return nil }
        var size: Int64 = 0
        if first == "b" || first == "c" {
            // "major, minor" (GNU and BusyBox), or a single number.
            if sizeWord.hasSuffix(",") { guard word() != nil else { return nil } }
        } else {
            if sizeWord.hasSuffix(",") { sizeWord.removeLast() }
            guard let value = Int64(sizeWord), value >= 0 else { return nil }
            size = value
        }

        // Date: "Jan  5 10:30", "Jan  5  2023" (GNU, BusyBox) or "2024-01-05 10:30[:00[.0]] [+0000]" (toybox, --time-style).
        guard let one = word() else { return nil }
        var dateParts: [Substring] = [one]
        if one.count == 10, one.dropFirst(4).first == "-", one.dropFirst(7).first == "-" {
            guard let time = word(), time.contains(":") else { return nil }
            dateParts.append(time)
            let afterTime = rest
            if let zone = word(), zone.count == 5, zone.first == "+" || zone.first == "-", Int(zone.dropFirst()) != nil { dateParts.append(zone) } else { rest = afterTime }
        } else {
            guard one.count >= 3, let day = word(), Int(day) != nil, let last = word(), last.contains(":") || Int(last) != nil else { return nil }
            dateParts += [day, last]
        }
        // Exactly one space separates the date from the name: further spaces belong to the name.
        guard rest.first == " " else { return nil }
        rest.removeFirst()
        guard !rest.isEmpty else { return nil }

        var name = String(rest)
        var target: String?
        let kind: RemoteEntry.Kind
        switch first {
        case "-": kind = .file
        case "d": kind = .directory
        case "l":
            kind = .link
            if let arrow = name.range(of: " -> ") {
                target = String(name[arrow.upperBound...])
                name = String(name[..<arrow.lowerBound])
            }
        default: kind = .other
        }
        return RemoteEntry(name: name, kind: kind, size: size, modified: dateParts.joined(separator: " "), mode: String(modeWord), linkTarget: target)
    }
}
