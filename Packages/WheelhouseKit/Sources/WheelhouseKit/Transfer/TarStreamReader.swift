import Foundation

/// Why an archive from a container was rejected. The container controls every byte of it.
public enum TarError: Error, Equatable, Sendable {
    case corrupt(String)
    case truncated
    case absolutePath(String)
    case parentPath(String)
    case outsideRequest(String)
    case duplicate(String)
    case tooManyEntries(limit: Int)
    case tooLarge(limit: Int64)
}

struct TarStreamEntry: Equatable {
    enum Kind: Equatable { case file, directory, symlink, hardlink, device, fifo, other }
    var path: String
    /// The name exactly as the archive holds it. Paths are compared on these bytes: two names that are not UTF-8 look the same as text.
    var raw: [UInt8]
    /// False when the name is not valid UTF-8 (the path is then a lossy copy, for messages only).
    var validName: Bool
    var kind: Kind
    var size: Int64
}

/// Receives the entries of a stream. `data` and `end` are only called for the entry last passed to `begin`.
protocol TarSink: AnyObject {
    func begin(_ entry: TarStreamEntry) throws
    func data(_ chunk: Data) throws
    func end() throws
}

/// A push parser: feed it chunks of any size. It holds at most one header block and one bounded metadata record.
struct TarStreamReader {
    static let maxMetadata = 64 * 1024
    static let maxTrailing = 1 << 20

    private enum Body {
        case entry, skip
        case meta(UInt8)
    }
    private var header: [UInt8] = []
    private var body: Body?
    private var remaining: Int64 = 0
    private var pad = 0
    private var meta: [UInt8] = []
    private var longName: [UInt8]?
    private var paxPath: [UInt8]?
    private var paxSize: Int64?
    private var headers = 0
    private var records = 0
    private var trailing = 0
    private(set) var ended = false
    let maxHeaders: Int

    init(maxHeaders: Int) { self.maxHeaders = maxHeaders }

    mutating func feed(_ chunk: Data, to sink: some TarSink) throws {
        var index = chunk.startIndex
        while index < chunk.endIndex {
            let available = chunk.endIndex - index
            if ended {
                trailing += available
                if trailing > Self.maxTrailing { throw TarError.corrupt("data after the end of the archive") }
                return
            }
            if let body {
                if remaining > 0 {
                    let take = Int(min(remaining, Int64(available)))
                    let part = chunk[index..<index + take]
                    switch body {
                    case .entry: try sink.data(Data(part))
                    case .meta: meta.append(contentsOf: part)
                    case .skip: break
                    }
                    remaining -= Int64(take)
                    index += take
                } else {
                    let take = min(pad, available)
                    pad -= take
                    index += take
                }
                if remaining == 0, pad == 0 { try finishBody(sink) }
            } else {
                let take = min(TarFormat.block - header.count, available)
                header.append(contentsOf: chunk[index..<index + take])
                index += take
                if header.count == TarFormat.block {
                    let block = header
                    header.removeAll(keepingCapacity: true)
                    try read(block, sink)
                }
            }
        }
    }

    /// Call when the stream is over: an archive without its end marker was cut short.
    func finish() throws {
        guard ended else { throw TarError.truncated }
    }

    private mutating func finishBody(_ sink: some TarSink) throws {
        guard let body else { return }
        self.body = nil
        switch body {
        case .entry: try sink.end()
        case .skip: break
        case .meta(let flag):
            switch flag {
            case UInt8(ascii: "L"): longName = Array(meta.prefix { $0 != 0 })
            case UInt8(ascii: "x"): try readPax(meta, global: false)
            case UInt8(ascii: "g"): try readPax(meta, global: true)
            default: break   // "K" (long link name): links are never created
            }
            meta.removeAll()
        }
    }

    private mutating func read(_ h: [UInt8], _ sink: some TarSink) throws {
        if h.allSatisfy({ $0 == 0 }) {
            ended = true
            return
        }
        guard let stored = Self.number(h[148..<156]), stored == Int64(TarFormat.checksum(h)) else { throw TarError.corrupt("bad header checksum") }
        guard var size = Self.number(h[124..<136]) else { throw TarError.corrupt("bad size") }
        let flag = h[156]
        switch flag {
        case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "x"), UInt8(ascii: "g"):
            guard size <= Int64(Self.maxMetadata) else { throw TarError.corrupt("oversized name record") }
            // Name records are bounded too, apart from the entries: pax archives carry one per file.
            records += 1
            if records > 2 * maxHeaders { throw TarError.tooManyEntries(limit: maxHeaders) }
            try start(.meta(flag), size: size, sink)
            return
        default: break
        }
        headers += 1
        if headers > maxHeaders { throw TarError.tooManyEntries(limit: maxHeaders) }
        if let paxSize { size = paxSize }
        var name: [UInt8]
        if let paxPath { name = paxPath }
        else if let longName { name = longName }
        else {
            name = Array(h[0..<100].prefix { $0 != 0 })
            // The prefix field exists in POSIX ustar only; GNU headers keep other data there.
            if Array(h[257..<263]) == Array("ustar".utf8) + [0] {
                let prefix = h[345..<500].prefix { $0 != 0 }
                if !prefix.isEmpty { name = Array(prefix) + [UInt8(ascii: "/")] + name }
            }
        }
        longName = nil; paxPath = nil; paxSize = nil

        let kind: TarStreamEntry.Kind
        switch flag {
        case 0, UInt8(ascii: "0"), UInt8(ascii: "7"): kind = name.last == UInt8(ascii: "/") ? .directory : .file
        case UInt8(ascii: "1"): kind = .hardlink
        case UInt8(ascii: "2"): kind = .symlink
        case UInt8(ascii: "3"), UInt8(ascii: "4"): kind = .device
        case UInt8(ascii: "5"): kind = .directory
        case UInt8(ascii: "6"): kind = .fifo
        case UInt8(ascii: "S"): throw TarError.corrupt("sparse files are not supported")
        default: kind = .other
        }
        // Only files carry data we keep. Links, devices and directories have no body in a well-formed archive.
        if kind == .hardlink || kind == .symlink || kind == .device || kind == .fifo || kind == .directory { size = 0 }
        let text = String(bytes: name, encoding: .utf8)
        try sink.begin(TarStreamEntry(path: text ?? String(decoding: name, as: UTF8.self), raw: name, validName: text != nil, kind: kind, size: size))
        try start(.entry, size: size, sink)
    }

    private mutating func start(_ body: Body, size: Int64, _ sink: some TarSink) throws {
        self.body = body
        remaining = size
        pad = TarFormat.padding(for: size)
        if remaining == 0, pad == 0 { try finishBody(sink) }
    }

    /// pax records are `<length> <key>=<value>\n`, the length counting the whole record.
    private mutating func readPax(_ bytes: [UInt8], global: Bool) throws {
        var i = 0
        while i < bytes.count, bytes[i] != 0 {
            guard let space = bytes[i...].firstIndex(of: 32), let length = Int(String(decoding: bytes[i..<space], as: UTF8.self)),
                  length > space - i + 1, length <= bytes.count - i, bytes[i + length - 1] == 10 else { throw TarError.corrupt("bad extended header") }
            let record = bytes[(space + 1)..<(i + length - 1)]
            guard let equals = record.firstIndex(of: UInt8(ascii: "=")) else { throw TarError.corrupt("bad extended header") }
            let key = String(decoding: record[record.startIndex..<equals], as: UTF8.self)
            let value = Array(record[(equals + 1)...])
            if global, key == "path" || key == "size" { throw TarError.corrupt("a global header renames entries") }
            switch key {
            case "path": paxPath = value
            case "size":
                guard let size = Int64(String(decoding: value, as: UTF8.self)), size >= 0, size < (1 << 50) else { throw TarError.corrupt("bad size") }
                paxSize = size
            default: break
            }
            i += length
        }
    }

    /// Octal text, or GNU base-256 (high bit set). nil for anything else, including negative values.
    static func number(_ field: ArraySlice<UInt8>) -> Int64? {
        guard let first = field.first else { return nil }
        if first & 0x80 != 0 {
            guard first == 0x80 else { return nil }
            var v: Int64 = 0
            for byte in field.dropFirst() {
                guard v < (1 << 50) else { return nil }
                v = v << 8 | Int64(byte)
            }
            return v
        }
        var v: Int64 = 0
        var digits = false
        for byte in field {
            if byte == 32, !digits { continue }
            if byte == 0 || byte == 32 { break }
            guard (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(byte), v < (1 << 50) else { return nil }
            v = v << 3 | Int64(byte - UInt8(ascii: "0"))
            digits = true
        }
        return v
    }
}
