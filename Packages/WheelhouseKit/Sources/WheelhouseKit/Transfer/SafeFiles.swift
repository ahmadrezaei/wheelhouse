import Foundation

/// Why a local file operation of a transfer failed.
public enum LocalFileError: Error, Equatable, Sendable {
    case system(String, code: Int32)
    case destinationExists(String)
    case changedWhileReading(String)
    case unsupported(String)
}

/// The few POSIX calls transfers need so that nothing on disk can redirect a read or a write: every path below a trusted directory
/// is walked one component at a time with `openat` and `O_NOFOLLOW`.
enum SafeFiles {
    static func fail(_ what: String) -> LocalFileError { .system(what, code: errno) }

    static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw fail("Open folder \(url.lastPathComponent)") }
        return fd
    }

    /// Opens (creating when asked) the directory `components` below `root`. The caller closes the result.
    static func descend(from root: Int32, _ components: ArraySlice<String>, create: Bool, created: () throws -> Void = {}) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw fail("Open folder") }
        for name in components {
            if create {
                if mkdirat(fd, name, 0o755) == 0 {
                    do { try created() } catch { close(fd); throw error }
                } else if errno != EEXIST {
                    let error = fail("Create folder \(name)")
                    close(fd)
                    throw error
                }
            }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let error = next < 0 ? fail("Open folder \(name)") : nil
            close(fd)
            if let error { throw error }
            fd = next
        }
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw fail("Write to disk")
                }
                offset += written
            }
        }
    }

    /// Marks a file that came from a container, so the system treats it like any other download.
    static func quarantine(_ fd: Int32) {
        let value = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Wheelhouse;"
        _ = value.withCString { fsetxattr(fd, "com.apple.quarantine", $0, strlen($0), 0, 0) }
    }

    /// A new private folder for unpacking, and what to delete afterwards (with it, the system folder made to hold it, if any).
    struct Staging {
        var url: URL
        var cleanup: [URL]
        func remove() { for item in cleanup { try? FileManager.default.removeItem(at: item) } }
    }

    private static func makePrivate(in parent: URL, prefix: String) -> URL? {
        var template = Array(parent.appending(path: prefix + "XXXXXX").path(percentEncoded: false).utf8CString)
        return template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }.map { URL(fileURLWithPath: String(cString: $0), isDirectory: true) }
    }

    /// Preferably next to `destination`, so the final move stays on one volume. `beside: false` skips that (tests of the fallback).
    static func stagingDirectory(for destination: URL, beside: Bool = true) throws -> Staging {
        let parent = destination.deletingLastPathComponent()
        if beside, let url = makePrivate(in: parent, prefix: ".wheelhouse-download-") { return Staging(url: url, cleanup: [url]) }
        // A sandboxed app may own the chosen item only, not its folder (a file promise). The system makes a new folder for this.
        let system = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
        guard let url = makePrivate(in: system ?? FileManager.default.temporaryDirectory, prefix: "wheelhouse-download-") else {
            throw fail("Create a temporary folder")
        }
        return Staging(url: url, cleanup: [url] + (system.map { [$0] } ?? []))
    }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0
    }

    /// Moves a finished item to `destination` without ever replacing or following what is already there.
    static func moveIntoPlace(_ source: URL, to destination: URL) throws {
        let from = source.path(percentEncoded: false), to = destination.path(percentEncoded: false)
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        switch errno {
        case EEXIST: throw LocalFileError.destinationExists(destination.lastPathComponent)
        case ENOTSUP, EXDEV:
            guard !exists(destination) else { throw LocalFileError.destinationExists(destination.lastPathComponent) }
            try FileManager.default.moveItem(at: source, to: destination)
        default: throw fail("Move \(destination.lastPathComponent) into place")
        }
    }
}
