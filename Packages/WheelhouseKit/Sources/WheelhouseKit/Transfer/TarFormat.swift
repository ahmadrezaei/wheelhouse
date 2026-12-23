import Foundation

/// The parts of the tar format that pod file transfers use: ustar, GNU long names and pax extended headers. The chart reader in
/// `Helm/TarReader.swift` is separate: it holds a whole archive in memory, which a transfer must not.
enum TarFormat {
    static let block = 512
    /// GNU tar reads records of 20 blocks, so a stream is padded to a whole record.
    static let record = 10_240

    static func padding(for size: Int64) -> Int { Int((Int64(block) - size % Int64(block)) % Int64(block)) }

    static func checksum(_ header: [UInt8]) -> Int {
        var sum = 0
        for (i, byte) in header.enumerated() { sum += (148..<156).contains(i) ? 32 : Int(byte) }
        return sum
    }

    // MARK: Writing

    /// Header blocks of one entry (`path` without a leading slash; directories end in "/"), GNU flavour.
    static func header(path: String, size: Int64, mode: Int, mtime: Int64, typeFlag: Character) -> Data {
        var out = Data()
        let name = Array(path.utf8)
        if name.count > 100 {
            let long = name + [0]
            out.append(rawHeader(name: Array("././@LongLink".utf8), size: Int64(long.count), mode: 0, mtime: 0, typeFlag: "L"))
            out.append(contentsOf: long)
            out.append(Data(count: padding(for: Int64(long.count))))
        }
        out.append(rawHeader(name: Array(name.prefix(100)), size: size, mode: mode, mtime: mtime, typeFlag: typeFlag))
        return out
    }

    private static func rawHeader(name: [UInt8], size: Int64, mode: Int, mtime: Int64, typeFlag: Character) -> Data {
        var h = [UInt8](repeating: 0, count: block)
        func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { h[offset + i] = b } }
        func octal(_ value: Int64, width: Int) -> [UInt8] {
            let digits = String(value, radix: 8)
            return Array((String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits).utf8) + [0]
        }
        put(name, at: 0)
        put(octal(Int64(mode & 0o7777), width: 8), at: 100)
        put(octal(0, width: 8), at: 108)
        put(octal(0, width: 8), at: 116)
        if size < (1 << 33) {
            put(octal(size, width: 12), at: 124)
        } else {
            // GNU base-256 for sizes that do not fit eleven octal digits.
            var field = [UInt8](repeating: 0, count: 12)
            var v = size
            for i in stride(from: 11, through: 1, by: -1) { field[i] = UInt8(v & 0xFF); v >>= 8 }
            field[0] = 0x80
            put(field, at: 124)
        }
        put(octal(min(max(mtime, 0), (1 << 33) - 1), width: 12), at: 136)
        h[156] = typeFlag.asciiValue ?? 48
        put(Array("ustar  ".utf8) + [0], at: 257)
        let sum = String(checksum(h), radix: 8)
        put(Array((String(repeating: "0", count: max(0, 6 - sum.count)) + sum).utf8) + [0, 32], at: 148)
        return Data(h)
    }

    /// Bytes that end a stream that has written `written` bytes so far: two zero blocks, then zeros up to a whole record.
    static func trailer(after written: Int64) -> Data {
        let end = written + Int64(2 * block)
        let pad = (Int64(record) - end % Int64(record)) % Int64(record)
        return Data(count: 2 * block + Int(pad))
    }
}
