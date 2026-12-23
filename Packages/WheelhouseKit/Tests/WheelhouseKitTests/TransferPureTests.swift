import Foundation
import Testing
@testable import WheelhouseKit

@Suite struct RemotePathTests {
    @Test func normalises() throws {
        #expect(try RemotePath.normalize("//var//log/./a/../b/") == "/var/log/b")
        #expect(try RemotePath.normalize("/../../..") == "/")
        #expect(try RemotePath.normalize("/-rf") == "/-rf")
        #expect(RemotePath.parent(of: "/a/b") == "/a")
        #expect(RemotePath.parent(of: "/a") == "/")
        #expect(RemotePath.name(of: "/") == nil)
    }

    @Test func rejects() {
        #expect(throws: RemotePath.Problem.containsNUL) { try RemotePath.normalize("/a\u{0}b") }
        #expect(throws: RemotePath.Problem.notAbsolute) { try RemotePath.normalize("a/b") }
        #expect(throws: RemotePath.Problem.empty) { try RemotePath.normalize("") }
        #expect(throws: (any Error).self) { try RemotePath.join("/a", "../b") }
        #expect(!RemotePath.isEntryName(".."))
    }
}

@Suite struct RemoteListingTests {
    private func parse(_ text: String) -> RemoteListing { RemoteListingParser.parse(Data(text.utf8)) }

    @Test func gnu() {
        let listing = parse("""
        total 24
        drwxr-xr-x 2 0 0    4096 Jan  5 10:30 bin
        -rw-r--r--. 1 1000 1000 12 Jan  5  2023  leading space
        lrwxrwxrwx 1 0 0       7 Jan  5 10:30 sbin -> usr/sbin
        crw-rw-rw- 1 0 0    1,   3 Jan  5 10:30 null
        -rwsr-xr-t+ 1 0 0      9 Dec 31 23:59 -rf
        """)
        #expect(listing.entries.map(\.name) == ["bin", " leading space", "sbin", "null", "-rf"])
        #expect(listing.entries.map(\.kind) == [.directory, .file, .link, .other, .file])
        #expect(listing.entries[1].size == 12)
        #expect(listing.entries[2].linkTarget == "usr/sbin")
        #expect(listing.unreadable == 0)
    }

    @Test func busyBoxAndToybox() {
        let listing = parse("""
        -rw-r--r--    1 0        0                0 Jan  1  1970 empty file
        drwxrwxrwt    2 0        0               40 Mar 12 09:00 tmp
        -rw-r--r--  1 0 0 1234 2024-01-05 10:30 toybox.txt
        -rw-r--r--  1 0 0 5 2024-01-05 10:30:11.000000000 +0000 long iso
        """)
        #expect(listing.entries.map(\.name) == ["empty file", "tmp", "toybox.txt", "long iso"])
        #expect(listing.entries.map(\.size) == [0, 40, 1234, 5])
        #expect(listing.unreadable == 0)
    }

    @Test func hostileLinesAreCountedNotTrusted() {
        var data = Data("""
        garbage
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 ../../etc/passwd
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 a/b
        -rw-r--r-- 1 0 0 -5 Jan  5 10:30 negative
        -rw-r--r-- 1 0 0 99999999999999999999999 Jan  5 10:30 huge
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 same
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 same

        """.utf8)
        data.append(Data("-rw-r--r-- 1 0 0 1 Jan  5 10:30 bad".utf8))
        data.append(contentsOf: [0xFF, 0xFE, 10])
        let listing = RemoteListingParser.parse(data)
        #expect(listing.entries.map(\.name) == ["same"])
        #expect(listing.unreadable == 7)
    }

    @Test func doubtfulNamesAreMarked() {
        let listing = parse("""
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 a?b
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 new
        line
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 twice
        -rw-r--r-- 1 0 0 2 Jan  5 10:30 twice
        -rw-r--r-- 1 0 0 1 Jan  5 10:30 a -> b
        lrwxrwxrwx 1 0 0 1 Jan  5 10:30 l -> target
        -rw-r--r-- 1 0 0 6 Jan  5 10:30 日本.txt
        """)
        #expect(listing.entries.map(\.name) == ["a?b", "new", "twice", "a -> b", "l", "日本.txt"])
        #expect(listing.entries.map(\.doubt) == [.unsure, .unsure, .shared, nil, nil, nil])
        #expect(listing.entries[3].linkTarget == nil && listing.entries[3].kind == .file)
    }

    @Test func caps() {
        let text = (0..<30).map { "-rw-r--r-- 1 0 0 1 Jan  5 10:30 f\($0)" }.joined(separator: "\n")
        let listing = RemoteListingParser.parse(Data(text.utf8), limit: 20)
        #expect(listing.entries.count == 20)
        #expect(listing.dropped == 10)
    }
}

@Suite struct TarExtractorTests {
    /// Extracts `archive` for the name "data" into a fresh staging folder.
    private func extract(_ archive: Data, chunk: Int = 97, limits: TransferLimits = TransferLimits()) throws -> (URL, TarExtractor) {
        let staging = try temporaryFolder()
        let extractor = try TarExtractor(staging: staging, name: "data", limits: limits)
        var reader = TarStreamReader(maxHeaders: limits.maxEntries)
        for start in stride(from: 0, to: archive.count, by: chunk) { try reader.feed(archive[start..<min(start + chunk, archive.count)], to: extractor) }
        try reader.finish()
        return (staging, extractor)
    }

    private func permissions(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
    }

    @Test func writesFilesAndFoldersWithoutExecuteBits() throws {
        var tar = TarBuilder()
        tar.add("data/", type: "5", mode: 0o777)
        tar.add("data/run.sh", content: Data("#!/bin/sh\n".utf8), mode: 0o4777)
        tar.add("data/deep/er/big", content: Data(repeating: 7, count: 100_000))
        tar.add("data/" + String(repeating: "n", count: 180), content: Data("long".utf8))
        let (staging, extractor) = try extract(tar.finished)
        #expect(extractor.files == 3)
        #expect(extractor.bytes == 100_014)
        #expect(try permissions(staging.appending(path: "data/run.sh")) & 0o7111 == 0)
        #expect(try Data(contentsOf: staging.appending(path: "data/deep/er/big")).count == 100_000)
        #expect(FileManager.default.fileExists(atPath: staging.appending(path: "data/" + String(repeating: "n", count: 180)).path))
    }

    @Test(arguments: [
        ("/etc/passwd", TarError.absolutePath("/etc/passwd")),
        ("data/../../escape", TarError.parentPath("data/../../escape")),
        ("../data", TarError.parentPath("../data")),
        ("other/file", TarError.outsideRequest("other/file")),
        ("datax", TarError.outsideRequest("datax")),
    ])
    func rejectsPaths(path: String, error: TarError) {
        var tar = TarBuilder()
        tar.add(path, content: Data("x".utf8))
        #expect(throws: error) { try extract(tar.finished) }
    }

    @Test func rejectsDuplicates() {
        var tar = TarBuilder()
        tar.add("data/a", content: Data("1".utf8))
        tar.add("./data/a", content: Data("2".utf8))
        #expect(throws: TarError.duplicate("./data/a")) { try extract(tar.finished) }
    }

    @Test func linksAndDevicesAreSkippedAndNeverFollowed() throws {
        let outside = try temporaryFolder()
        var tar = TarBuilder()
        tar.add("data/", type: "5")
        tar.add("data/link", type: "2", link: outside.path)
        tar.add("data/link/planted", content: Data("x".utf8))
        tar.add("data/hard", type: "1", link: "/etc/passwd")
        tar.add("data/dev", type: "3")
        tar.add("data/pipe", type: "6")
        let (staging, extractor) = try extract(tar.finished)
        #expect(extractor.skipped.map(\.reason) == [.symbolicLink, .hardLink, .device, .fifo])
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        // The planted file went into a real folder inside staging, not through the link.
        let type = try FileManager.default.attributesOfItem(atPath: staging.appending(path: "data/link").path)[.type] as? FileAttributeType
        #expect(type == .typeDirectory)
    }

    @Test func aLinkAlreadyInTheStagingFolderIsNotFollowed() throws {
        let outside = try temporaryFolder()
        let staging = try temporaryFolder()
        try FileManager.default.createDirectory(at: staging.appending(path: "data"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: staging.appending(path: "data/sub"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: staging.appending(path: "data/file"), withDestinationURL: outside.appending(path: "victim"))
        for path in ["data/sub/x", "data/file"] {
            let extractor = try TarExtractor(staging: staging, name: "data", limits: TransferLimits())
            var reader = TarStreamReader(maxHeaders: 10)
            var tar = TarBuilder()
            tar.add(path, content: Data("x".utf8))
            #expect(throws: LocalFileError.self) { try reader.feed(tar.finished, to: extractor) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func namesThatDifferOnlyByCaseDoNotOverwrite() throws {
        var tar = TarBuilder()
        tar.add("data/File", content: Data("first".utf8))
        tar.add("data/file", content: Data("second".utf8))
        let (staging, extractor) = try extract(tar.finished)
        #expect(extractor.skipped.map(\.reason) == [.caseClash])
        #expect(try String(contentsOf: staging.appending(path: "data/File"), encoding: .utf8) == "first")
    }

    @Test func aPaxLengthNearTheLimitDoesNotTrap() {
        for body in ["6 a=b\n9223372036854775807 path=x\n", "9223372036854775807 path=x\n", "-6 a=b\n", "99999999999999999999 a=b\n"] {
            var tar = TarBuilder()
            tar.add("PaxHeaders/x", type: "x", content: Data(body.utf8))
            tar.add("data", content: Data())
            #expect(throws: TarError.corrupt("bad extended header")) { try extract(tar.finished) }
        }
    }

    /// Mutated but otherwise valid archives, fed in random pieces: they may be rejected, they must never trap. Deterministic.
    @Test func fuzz() throws {
        var random = SeededGenerator(seed: 0x5EED)
        var base = TarBuilder()
        base.add("data/", type: "5")
        base.add("PaxHeaders/x", type: "x", content: Data("17 path=data/pax\n10 size=3\n".utf8))
        base.add("data/p", content: Data("abc".utf8))
        base.add("data/" + String(repeating: "n", count: 150), content: Data(count: 700))
        base.add("data/l", type: "2", link: "/x")
        let valid = base.finished
        let interesting: [UInt8] = [0, 0x20, 0x2F, 0x2E, 0x30, 0x37, 0x39, 0x3D, 0x0A, 0x80, 0xFF, 0x78, 0x4C, 0x53]
        for round in 0..<600 {
            var bytes = [UInt8](valid)
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                let at = Int.random(in: 0..<min(bytes.count, 4096), using: &random)
                if Bool.random(using: &random) { bytes[at] = interesting.randomElement(using: &random) ?? 0 }
                else { for i in at..<min(bytes.count, at + 19) { bytes[i] = [0x39, 0xFF, 0x37].randomElement(using: &random) ?? 0 } }
            }
            // Give most headers a valid checksum again, so the damage reaches the field parsers.
            if round % 5 != 0 {
                for start in stride(from: 0, to: min(bytes.count, 4096), by: 512) where bytes[start + 257] == UInt8(ascii: "u") {
                    var header = Array(bytes[start..<start + 512])
                    TarBuilder.sign(&header)
                    bytes.replaceSubrange(start..<start + 512, with: header)
                }
            }
            let staging = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: staging) }
            let extractor = try TarExtractor(staging: staging, name: "data", limits: TransferLimits(maxEntries: 50, maxBytes: 100_000))
            var reader = TarStreamReader(maxHeaders: 50)
            var offset = 0
            do {
                while offset < bytes.count {
                    let take = min(Int.random(in: 1...1500, using: &random), bytes.count - offset)
                    try reader.feed(Data(bytes[offset..<offset + take]), to: extractor)
                    offset += take
                }
                try reader.finish()
            } catch {}
        }
    }

    @Test func namesAndFoldersAreBounded() {
        var long = TarBuilder()
        long.add("data/" + String(repeating: "x", count: 60_000))
        #expect(throws: TarError.corrupt("a name is too long")) { try extract(long.finished, chunk: 4096) }
        // Folders implied by paths count as entries.
        var deep = TarBuilder()
        for i in 0..<4 { deep.add("data/\(i)/" + Array(repeating: "d", count: 20).joined(separator: "/") + "/f") }
        #expect(throws: TarError.tooManyEntries(limit: 50)) { try extract(deep.finished, limits: TransferLimits(maxEntries: 50)) }
        var total = TarBuilder()
        let part = String(repeating: "y", count: 200)
        for i in 0..<4600 { total.add("data/\(i)" + String(repeating: "/" + part, count: 19), type: "3") }
        #expect(throws: TarError.corrupt("too many long names")) { try extract(total.finished, chunk: 65536) }
    }

    @Test func theSkippedListIsBounded() throws {
        var tar = TarBuilder()
        for i in 0..<700 { tar.add("data/\(i)" + String(repeating: "s", count: 2000), type: "2", link: "x") }
        let (_, extractor) = try extract(tar.finished, chunk: 65536)
        #expect(extractor.skippedCount == 700)
        #expect(extractor.skipped.count == TarExtractor.maxSkippedListed)
        #expect(extractor.skipped.allSatisfy { $0.path.utf8.count <= TarExtractor.maxSkippedPathBytes })
    }

    @Test func ordinaryFoldersWithAwkwardNamesAreNotRejected() throws {
        var tar = TarBuilder()
        tar.add("data/", type: "5")
        // Two names that are not UTF-8 and look the same as text: GNU long names carry the raw bytes.
        for byte: UInt8 in [0xFF, 0xFE] {
            var header = [UInt8](TarFormat.header(path: "data/n?", size: 0, mode: 0o644, mtime: 0, typeFlag: "0"))
            header[6] = byte
            TarBuilder.sign(&header)
            tar.data.append(contentsOf: header)
        }
        tar.add("data/Foo", content: Data("file".utf8))
        tar.add("data/foo/", type: "5")
        tar.add("data/foo/inner", content: Data("x".utf8))
        tar.add("data/bar/x", content: Data("x".utf8))
        tar.add("data/Bar", content: Data("y".utf8))
        tar.add("data/ok", content: Data("ok".utf8))
        let (staging, extractor) = try extract(tar.finished)
        #expect(extractor.skipped.map(\.reason) == [.badName, .badName, .caseClash, .caseClash])
        #expect(extractor.skippedCount == 5)   // and the file inside the folder that was left out
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.appending(path: "data").path).sorted() == ["Foo", "bar", "ok"])
    }

    @Test func theFallbackStagingFolderLeavesNothing() throws {
        let destination = try temporaryFolder().appending(path: "out")
        let staging = try SafeFiles.stagingDirectory(for: destination, beside: false)
        #expect(staging.cleanup.count == 2)
        #expect(FileManager.default.fileExists(atPath: staging.url.path))
        staging.remove()
        #expect(staging.cleanup.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func limits() {
        var big = TarBuilder()
        big.add("data", content: Data(count: 2000))
        #expect(throws: TarError.tooLarge(limit: 1000)) { try extract(big.finished, limits: TransferLimits(maxBytes: 1000)) }
        // A header that only claims to be huge is refused before anything is written.
        var claim = TarBuilder()
        claim.add("data", size: 1 << 40)
        #expect(throws: TarError.tooLarge(limit: TransferLimits.defaultBytes)) { try extract(claim.finished) }
        var many = TarBuilder()
        for i in 0..<20 { many.add("data/\(i)") }
        #expect(throws: TarError.tooManyEntries(limit: 10)) { try extract(many.finished, limits: TransferLimits(maxEntries: 10)) }
        var records = TarBuilder()
        for _ in 0..<30 { records.add("././@LongLink", type: "L", content: Data("data/x\u{0}".utf8)) }
        #expect(throws: TarError.tooManyEntries(limit: 10)) { try extract(records.finished, limits: TransferLimits(maxEntries: 10)) }
    }

    @Test func paxHeaders() throws {
        func record(_ key: String, _ value: String) -> String {
            let body = " \(key)=\(value)\n"
            var length = body.utf8.count
            while "\(length)".utf8.count + body.utf8.count != length { length = "\(length)".utf8.count + body.utf8.count }
            return "\(length)\(body)"
        }
        var tar = TarBuilder()
        tar.add("PaxHeaders/x", type: "x", content: Data(record("path", "data/é-name").utf8))
        tar.add("ignored", content: Data("hi".utf8))
        let (staging, _) = try extract(tar.finished)
        #expect(FileManager.default.fileExists(atPath: staging.appending(path: "data/é-name").path))

        var escape = TarBuilder()
        escape.add("PaxHeaders/x", type: "x", content: Data(record("path", "../../escape").utf8))
        escape.add("data", content: Data("hi".utf8))
        #expect(throws: TarError.parentPath("../../escape")) { try extract(escape.finished) }

        for bad in ["99999 path=x\n", "nonsense", "3 =\n", record("size", "-1")] {
            var broken = TarBuilder()
            broken.add("PaxHeaders/x", type: "x", content: Data(bad.utf8))
            broken.add("data", content: Data())
            #expect(throws: TarError.self) { try extract(broken.finished) }
        }
        var huge = TarBuilder()
        huge.add("././@LongLink", type: "L", size: 1 << 20)
        #expect(throws: TarError.corrupt("oversized name record")) { try extract(huge.finished) }
    }

    @Test func truncatedCorruptAndTrailingData() {
        var tar = TarBuilder()
        tar.add("data", content: Data(count: 3000))
        #expect(throws: TarError.truncated) { try extract(Data(tar.data.prefix(1500))) }
        #expect(throws: TarError.truncated) { try extract(tar.data) }   // no end marker
        var damaged = tar.finished
        damaged[0] ^= 1
        #expect(throws: TarError.corrupt("bad header checksum")) { try extract(damaged) }
        #expect(throws: TarError.self) { try extract(tar.finished + Data(repeating: 1, count: 3 << 20), chunk: 65536) }
        #expect(TarStreamReader.number([0xFF, 1][...]) == nil)
        #expect(TarStreamReader.number(ArraySlice("-12".utf8)) == nil)
    }

    @Test func randomBytesNeverCrash() throws {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var tar = TarBuilder()
            tar.add("data/a", content: Data("abc".utf8))
            var bytes = tar.finished
            for _ in 0..<8 { bytes[Int.random(in: 0..<1536, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            var header = [UInt8](bytes.prefix(512))
            TarBuilder.sign(&header)   // a valid checksum lets the damage reach the field parsers
            bytes.replaceSubrange(0..<512, with: header)
            _ = try? extract(bytes)
        }
    }

    @Test func readsWhatTheSystemTarWrites() throws {
        let source = try temporaryFolder()
        let folder = source.appending(path: "data")
        try FileManager.default.createDirectory(at: folder.appending(path: String(repeating: "d", count: 90)), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appending(path: String(repeating: "d", count: 90) + "/" + String(repeating: "f", count: 90)))
        try Data("é".utf8).write(to: folder.appending(path: "café"))
        for format in ["ustar", "pax", "gnutar"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["--no-xattrs", "--no-mac-metadata", "--format", format, "-cf", "-", "-C", source.path, "--", "data"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let archive = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            // ustar can't hold a name part over 100 bytes; these fit its prefix field.
            let (_, extractor) = try extract(archive)
            #expect(extractor.files == 2, "\(format)")
        }
    }
}

@Suite struct UploadPlanTests {
    @Test func scansSkipsLinksAndTheSystemTarReadsTheStream() throws {
        let source = try temporaryFolder()
        let folder = source.appending(path: "up")
        try FileManager.default.createDirectory(at: folder.appending(path: "empty"), withIntermediateDirectories: true)
        try Data(repeating: 3, count: 200_000).write(to: folder.appending(path: "big.bin"))
        try Data("x".utf8).write(to: folder.appending(path: "-dash"))
        try Data("y".utf8).write(to: folder.appending(path: String(repeating: "L", count: 150)))
        try Data().write(to: folder.appending(path: "zero"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        let plan = try UploadPlan.scan([folder])
        #expect(plan.topLevel == ["up"])
        #expect(plan.totalBytes == 200_002)
        #expect(plan.fileCount == 4)
        #expect(plan.skippedLinks == ["up/link"])

        var stream = UploadStream(plan)
        var archive = Data()
        while let chunk = try stream.nextChunk() {
            #expect(chunk.count <= 64 * 1024)
            archive.append(chunk)
        }
        #expect(archive.count % TarFormat.record == 0)
        #expect(stream.sentBytes == 200_002)

        let out = try temporaryFolder()
        // From a file, not a pipe: tar leaves at the end marker, and writing the rest of the padding would raise SIGPIPE here.
        let file = out.appending(path: "plan.tar")
        try archive.write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["xf", file.path, "-C", out.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try Data(contentsOf: out.appending(path: "up/big.bin")).count == 200_000)
        #expect(FileManager.default.fileExists(atPath: out.appending(path: "up/" + String(repeating: "L", count: 150)).path))
        #expect(FileManager.default.fileExists(atPath: out.appending(path: "up/empty").path))
        #expect(!FileManager.default.fileExists(atPath: out.appending(path: "up/link").path))
    }

    @Test func aFileSwappedForALinkAfterTheScanIsNotRead() throws {
        let source = try temporaryFolder()
        let file = source.appending(path: "f")
        try Data("secret".utf8).write(to: file)
        let plan = try UploadPlan.scan([file])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        var stream = UploadStream(plan)
        #expect(throws: LocalFileError.self) { while try stream.nextChunk() != nil {} }
    }

    @Test func problems() throws {
        let a = try temporaryFolder(), b = try temporaryFolder()
        try Data().write(to: a.appending(path: "n"))
        try Data().write(to: b.appending(path: "n"))
        #expect(throws: UploadPlan.Problem.duplicateName("n")) { try UploadPlan.scan([a.appending(path: "n"), b.appending(path: "n")]) }
        #expect(throws: UploadPlan.Problem.nothingToSend) { try UploadPlan.scan([]) }
        #expect(throws: UploadPlan.Problem.tooManyEntries(limit: 0)) { try UploadPlan.scan([a], maxEntries: 0) }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
