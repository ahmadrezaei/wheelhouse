import Foundation

/// What an upload will send: the chosen files and folders, walked once before the person confirms. Symbolic links and special files
/// are never followed or sent.
public struct UploadPlan: Sendable {
    public struct Item: Sendable, Hashable {
        /// The folder that holds the chosen file or folder.
        var base: URL
        /// Components below `base`; also the path inside the archive.
        var components: [String]
        public var isDirectory: Bool
        public var size: Int64
        var mode: Int
        var mtime: Int64
        public var path: String { components.joined(separator: "/") }
    }

    public var items: [Item]
    /// The names chosen at the top level.
    public var topLevel: [String]
    public var totalBytes: Int64
    public var skippedLinks: [String]

    public var fileCount: Int { items.filter { !$0.isDirectory }.count }

    public enum Problem: Error, Equatable, Sendable {
        case nothingToSend
        case duplicateName(String)
        case badName(String)
        case tooManyEntries(limit: Int)
    }

    public static func scan(_ urls: [URL], maxEntries: Int = 100_000) throws -> UploadPlan {
        var plan = UploadPlan(items: [], topLevel: [], totalBytes: 0, skippedLinks: [])
        var names = Set<String>()
        for url in urls {
            let name = url.lastPathComponent
            guard RemotePath.isEntryName(name) else { throw Problem.badName(name) }
            guard names.insert(name).inserted else { throw Problem.duplicateName(name) }
            let base = url.deletingLastPathComponent()
            let before = plan.items.count
            var pending: [[String]] = [[name]]
            while let components = pending.popLast() {
                try Task.checkCancellation()
                let full = components.reduce(base) { $0.appending(path: $1) }.path(percentEncoded: false)
                let trimmed = full.count > 1 && full.hasSuffix("/") ? String(full.dropLast()) : full
                var info = stat()
                guard lstat(trimmed, &info) == 0 else { throw SafeFiles.fail("Read \(components.joined(separator: "/"))") }
                let type = info.st_mode & S_IFMT
                guard type == S_IFREG || type == S_IFDIR else { plan.skippedLinks.append(components.joined(separator: "/")); continue }
                let isDirectory = type == S_IFDIR
                let size = isDirectory ? 0 : Int64(info.st_size)
                plan.items.append(Item(base: base, components: components, isDirectory: isDirectory, size: size,
                                       mode: Int(info.st_mode & 0o777), mtime: Int64(info.st_mtimespec.tv_sec)))
                plan.totalBytes += size
                guard plan.items.count <= maxEntries else { throw Problem.tooManyEntries(limit: maxEntries) }
                if isDirectory {
                    // Reverse order because the stack pops from the end: the archive lists names in order.
                    for child in try FileManager.default.contentsOfDirectory(atPath: trimmed).sorted().reversed() { pending.append(components + [child]) }
                }
            }
            if plan.items.count > before { plan.topLevel.append(name) }
        }
        guard !plan.items.isEmpty else { throw Problem.nothingToSend }
        return plan
    }
}

/// Produces the tar stream of a plan a chunk at a time, so memory does not grow with the files.
struct UploadStream {
    static let chunk = 32 * 1024

    private let items: [UploadPlan.Item]
    private var next = 0
    private var file: Int32 = -1
    private var remaining: Int64 = 0
    private var size: Int64 = 0
    private var name = ""
    private var written: Int64 = 0
    private var done = false
    /// File bytes produced so far (headers not counted), for progress.
    private(set) var sentBytes: Int64 = 0

    init(_ plan: UploadPlan) { items = plan.items }

    mutating func close() {
        if file >= 0 { Darwin.close(file); file = -1 }
    }

    /// nil when the archive, including its trailer, has been produced.
    mutating func nextChunk() throws -> Data? {
        if done { return nil }
        if remaining > 0 {
            var buffer = Data(count: Int(min(Int64(Self.chunk), remaining)))
            let count = buffer.withUnsafeMutableBytes { read(file, $0.baseAddress, $0.count) }
            guard count > 0 else { throw LocalFileError.changedWhileReading(name) }
            buffer.removeSubrange(count..<buffer.count)
            remaining -= Int64(count)
            sentBytes += Int64(count)
            if remaining == 0 {
                var info = stat()
                guard fstat(file, &info) == 0, Int64(info.st_size) == size else { throw LocalFileError.changedWhileReading(name) }
                close()
                buffer.append(Data(count: TarFormat.padding(for: size)))
            }
            written += Int64(buffer.count)
            return buffer
        }
        if next == items.count {
            done = true
            return TarFormat.trailer(after: written)
        }
        let item = items[next]
        next += 1
        if !item.isDirectory {
            // Opened one component at a time without following links: a file swapped for a link after the scan is not read.
            let root = try SafeFiles.openDirectory(item.base)
            defer { Darwin.close(root) }
            let parent = try SafeFiles.descend(from: root, item.components.dropLast(), create: false)
            defer { Darwin.close(parent) }
            let fd = openat(parent, item.components[item.components.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw SafeFiles.fail("Read \(item.path)") }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int64(info.st_size) == item.size else {
                Darwin.close(fd)
                throw LocalFileError.changedWhileReading(item.path)
            }
            if item.size > 0 { file = fd } else { Darwin.close(fd) }
            remaining = item.size
            size = item.size
            name = item.path
        }
        let header = TarFormat.header(path: item.isDirectory ? item.path + "/" : item.path, size: item.isDirectory ? 0 : item.size,
                                      mode: item.mode, mtime: item.mtime, typeFlag: item.isDirectory ? "5" : "0")
        written += Int64(header.count)
        return header
    }
}
