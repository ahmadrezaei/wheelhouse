import CryptoKit
import Foundation

/// Why an entry of a download was left out.
public struct SkippedEntry: Hashable, Sendable {
    public enum Reason: String, Hashable, Sendable {
        case symbolicLink = "symbolic link"
        case hardLink = "hard link"
        case device = "device"
        case fifo = "named pipe"
        case unsupported = "unsupported entry"
        case badName = "name can't be used on this Mac"
        case caseClash = "name differs only by capitals"
    }
    public var path: String
    public var reason: Reason
    public init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}

public struct TransferLimits: Hashable, Sendable {
    public var maxEntries: Int
    public var maxBytes: Int64
    public static let defaultBytes: Int64 = 1 << 30
    public init(maxEntries: Int = 100_000, maxBytes: Int64 = TransferLimits.defaultBytes) {
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
    }
}

/// Writes the entries of a hostile archive below a private staging directory. Only regular files and directories under the requested
/// name are created; no links are ever made, no existing file is opened, and no execute bit is taken from the container.
///
/// Memory is bounded whatever the archive holds: names are capped one by one and in total, what has been seen is kept as fixed-size
/// digests, every created folder counts as an entry, and the list of skipped entries is capped in count and length.
final class TarExtractor: TarSink {
    static let maxDepth = 128
    static let maxSkippedListed = 500
    static let maxPathBytes = 4096
    static let maxTotalNameBytes = 16 << 20
    static let maxSkippedPathBytes = 256

    private struct Key: Hashable {
        let a, b: UInt64
        init(_ bytes: some Sequence<UInt8>) {
            let digest = SHA256.hash(data: Data(bytes))
            (a, b) = digest.withUnsafeBytes { ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        }
    }

    private let rootFD: Int32
    private let name: String
    private let limits: TransferLimits
    /// Exact bytes of every entry, so a repeated one is rejected.
    private var seen = Set<Key>()
    /// The case-folded form of every file and folder made so far (true for a folder), to catch APFS collisions.
    private var folded: [Key: Bool] = [:]
    /// Folders that were left out: their contents are left out with them.
    private var skippedFolders = Set<Key>()
    private var nameBytes = 0
    private var entries = 0
    private var file: Int32 = -1
    private(set) var bytes: Int64 = 0
    private(set) var files = 0
    private(set) var directories = 0
    private(set) var skipped: [SkippedEntry] = []
    private(set) var skippedCount = 0

    init(staging: URL, name: String, limits: TransferLimits) throws {
        rootFD = try SafeFiles.openDirectory(staging)
        self.name = name
        self.limits = limits
    }

    deinit {
        if file >= 0 { close(file) }
        close(rootFD)
    }

    private func skip(_ path: String, _ reason: SkippedEntry.Reason) {
        skippedCount += 1
        guard skipped.count < Self.maxSkippedListed else { return }
        skipped.append(SkippedEntry(path: String(decoding: path.utf8.prefix(Self.maxSkippedPathBytes), as: UTF8.self), reason: reason))
    }

    private func countEntry() throws {
        entries += 1
        if entries > limits.maxEntries { throw TarError.tooManyEntries(limit: limits.maxEntries) }
    }

    /// The raw components of an entry path, or a rejection of the whole archive.
    static func components(of raw: [UInt8], path: @autoclosure () -> String, under name: String) throws -> [ArraySlice<UInt8>] {
        guard raw.count <= maxPathBytes else { throw TarError.corrupt("a name is too long") }
        guard raw.first != UInt8(ascii: "/") else { throw TarError.absolutePath(path()) }
        guard !raw.contains(0) else { throw TarError.corrupt("NUL in a name") }
        var parts: [ArraySlice<UInt8>] = []
        for part in raw.split(separator: UInt8(ascii: "/")) {
            if part.elementsEqual(".".utf8) { continue }
            guard !part.elementsEqual("..".utf8) else { throw TarError.parentPath(path()) }
            parts.append(part)
        }
        guard let first = parts.first, first.elementsEqual(name.utf8) else { throw TarError.outsideRequest(path()) }
        return parts
    }

    private static func fold(_ path: String) -> Key {
        Key(path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil).utf8)
    }

    func begin(_ entry: TarStreamEntry) throws {
        let raw = try Self.components(of: entry.raw, path: entry.path, under: name)
        nameBytes += entry.raw.count
        guard nameBytes <= Self.maxTotalNameBytes else { throw TarError.corrupt("too many long names") }
        try countEntry()
        let joined = Array(raw.joined(separator: "/".utf8))
        guard seen.insert(Key(joined)).inserted else { throw TarError.duplicate(entry.path) }

        // Anything below a folder that was left out is left out too.
        var prefix: [UInt8] = []
        for part in raw.dropLast() {
            if !prefix.isEmpty { prefix.append(UInt8(ascii: "/")) }
            prefix += part
            if skippedFolders.contains(Key(prefix)) { skippedCount += 1; return }
        }
        let isDirectory = entry.kind == .directory
        func leaveOut(_ reason: SkippedEntry.Reason) {
            if isDirectory { skippedFolders.insert(Key(joined)) }
            skip(entry.path, reason)
        }
        switch entry.kind {
        case .symlink: return leaveOut(.symbolicLink)
        case .hardlink: return leaveOut(.hardLink)
        case .device: return leaveOut(.device)
        case .fifo: return leaveOut(.fifo)
        case .other: return leaveOut(.unsupported)
        case .file, .directory: break
        }
        let parts = raw.compactMap { String(bytes: $0, encoding: .utf8) }
        guard parts.count == raw.count, parts.count <= Self.maxDepth, parts.allSatisfy({ $0.utf8.count <= 255 }) else { return leaveOut(.badName) }

        // A folder and a file can't share a name here, however the capitals differ: that includes folders only named by a path.
        var path = ""
        for (index, part) in parts.enumerated() {
            path += index == 0 ? part : "/" + part
            let folder = index < parts.count - 1 || isDirectory
            if let isFolder = folded[Self.fold(path)], !(isFolder && folder) {
                if index < parts.count - 1 { skippedFolders.insert(Key(raw.prefix(index + 1).joined(separator: "/".utf8))) }
                return leaveOut(.caseClash)
            }
        }

        if isDirectory {
            close(try makeFolders(parts[...]))
            directories += 1
            return
        }
        let (total, overflow) = bytes.addingReportingOverflow(entry.size)
        guard !overflow, total <= limits.maxBytes else { throw TarError.tooLarge(limit: limits.maxBytes) }
        let parent = try makeFolders(parts.dropLast())
        defer { close(parent) }
        let leaf = parts[parts.count - 1]
        let fd = openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if fd < 0 {
            let code = errno
            // Two names this Mac treats as one, by a rule the folding above does not know. A link is not one of them.
            var info = stat()
            if code == EEXIST, fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG { return leaveOut(.caseClash) }
            throw LocalFileError.system("Create \(leaf)", code: code)
        }
        folded[Self.fold(path)] = false
        bytes = total
        SafeFiles.quarantine(fd)
        file = fd
        files += 1
    }

    /// Makes and opens the folders `parts`, counting each new one and remembering its name. The caller closes the result.
    private func makeFolders(_ parts: ArraySlice<String>) throws -> Int32 {
        var path = ""
        for part in parts {
            path += path.isEmpty ? part : "/" + part
            folded[Self.fold(path)] = true
        }
        // The entry itself was counted already; only folders it implies are extra, and they count on creation.
        return try SafeFiles.descend(from: rootFD, parts, create: true) { try self.countEntry() }
    }

    func data(_ chunk: Data) throws {
        // A skipped entry has no open file: its bytes are dropped.
        if file >= 0 { try SafeFiles.writeAll(file, chunk) }
    }

    func end() throws {
        guard file >= 0 else { return }
        let fd = file
        file = -1
        guard close(fd) == 0 else { throw SafeFiles.fail("Write to disk") }
    }
}
