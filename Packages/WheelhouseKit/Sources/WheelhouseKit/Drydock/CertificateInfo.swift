import Foundation
import Security

/// The public facts of one certificate. Read from the DER bytes; no key material is involved.
public struct CertificateInfo: Sendable, Hashable, Codable {
    public var subject: String
    public var dnsNames: [String]
    /// The certificate has more names than ``dnsNames`` holds.
    public var namesCut = false
    public var issuer: String
    public var notBefore: Date
    public var notAfter: Date
    public var selfSigned: Bool
    public var serial: String

    public init(subject: String, dnsNames: [String], issuer: String, notBefore: Date, notAfter: Date, selfSigned: Bool, serial: String) {
        self.subject = subject
        self.dnsNames = dnsNames
        self.issuer = issuer
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.selfSigned = selfSigned
        self.serial = serial
    }
}

public enum CertificateParseError: Error, Equatable, Sendable {
    case tooLarge, noCertificate, malformed

    public var message: String {
        switch self {
        case .tooLarge: "The certificate data is too large."
        case .noCertificate: "No certificate was found in the data."
        case .malformed: "The certificate could not be read."
        }
    }
}

/// Reads PEM certificates. Security.framework decides whether the bytes are a certificate; the fields are read from the DER here,
/// because `SecCertificateCopyValues` exists on macOS only.
public enum CertificateParser {
    public static let pemByteLimit = 512 * 1024
    public static let chainLimit = 20
    public static let nameLimit = 200

    /// Every `CERTIFICATE` block of a bundle, in order. Other blocks (keys included) are ignored.
    public static func certificates(pem: String) throws -> [CertificateInfo] {
        guard pem.utf8.count <= pemByteLimit else { throw CertificateParseError.tooLarge }
        // A byte order mark, also one in the middle of joined files, hides the line it starts.
        let text = String(String.UnicodeScalarView(pem.unicodeScalars.filter { $0 != "\u{FEFF}" }))
        let blocks = PEM.decode(text).filter { $0.label == "CERTIFICATE" }
        // A block the decoder drops (damaged, or `TRUSTED CERTIFICATE`) would make the next certificate the leaf, so every
        // certificate marker line has to belong to a decoded block.
        let markers = text.split(whereSeparator: \.isNewline).filter { $0.contains("CERTIFICATE-----") }
        guard markers.filter({ $0.contains("BEGIN") }).count == blocks.count,
              markers.filter({ $0.contains("END") }).count == blocks.count else { throw CertificateParseError.malformed }
        guard !blocks.isEmpty else { throw CertificateParseError.noCertificate }
        return try blocks.prefix(chainLimit).map { try certificate(der: $0.der) }
    }

    /// The same for the base64 of a PEM bundle, as Secret data and `caBundle` carry it.
    public static func certificates(base64PEM: String) throws -> [CertificateInfo] {
        guard base64PEM.utf8.count <= pemByteLimit * 2 else { throw CertificateParseError.tooLarge }
        guard let data = Data(base64Encoded: base64PEM, options: .ignoreUnknownCharacters) else { throw CertificateParseError.malformed }
        return try certificates(pem: String(decoding: data, as: UTF8.self))
    }

    public static func certificate(der: Data) throws -> CertificateInfo {
        guard SecCertificateCreateWithData(nil, der as CFData) != nil else { throw CertificateParseError.malformed }
        do { return try fields(der) } catch { throw CertificateParseError.malformed }
    }

    private static func fields(_ der: Data) throws -> CertificateInfo {
        var outer = DERReader(der)
        var certificate = DERReader(try outer.next().content)
        var tbs = DERReader(try certificate.next().content)
        var serial = try tbs.next()
        if serial.tag == 0xA0 { serial = try tbs.next() }     // the explicit version, absent in v1
        _ = try tbs.next()                                    // signature algorithm
        let issuer = try tbs.next()
        var validity = DERReader(try tbs.next().content)
        guard let notBefore = date(try validity.next()), let notAfter = date(try validity.next()) else { throw CertificateParseError.malformed }
        let subject = try tbs.next()
        _ = try tbs.next()                                    // public key
        var names: [String] = []
        var cut = false
        while !tbs.isAtEnd {
            let element = try tbs.next()
            if element.tag == 0xA3 { (names, cut) = try alternativeNames(element.content) }
        }
        var info = CertificateInfo(subject: name(subject.content), dnsNames: names, issuer: name(issuer.content), notBefore: notBefore, notAfter: notAfter,
                               selfSigned: issuer.content == subject.content, serial: serialText(serial.content))
        info.namesCut = cut
        return info
    }

    private static func serialText(_ bytes: [UInt8]) -> String {
        bytes.drop { $0 == 0 }.prefix(32).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The common name, or the organisation when there is none.
    private static func name(_ content: [UInt8]) -> String {
        var common: String?
        var organisation: String?
        var sets = DERReader(content)
        while !sets.isAtEnd {
            guard let set = try? sets.next() else { break }
            var sequences = DERReader(set.content)
            while !sequences.isAtEnd {
                guard let sequence = try? sequences.next() else { break }
                var pair = DERReader(sequence.content)
                guard let oid = try? pair.next(), let value = try? pair.next() else { continue }
                if oid.content == [0x55, 0x04, 0x03] { common = text(value) }
                if oid.content == [0x55, 0x04, 0x0A] { organisation = text(value) }
            }
        }
        return common ?? organisation ?? "(no name)"
    }

    private static func text(_ element: DERReader.Element, limit: Int = nameLimit) -> String {
        let decoded: String
        if element.tag == 0x1E {   // BMPString: UTF-16 big endian
            decoded = String(bytes: element.content.prefix(limit * 2), encoding: .utf16BigEndian) ?? ""
        } else {
            decoded = String(decoding: element.content.prefix(limit), as: UTF8.self)
        }
        return String(String.UnicodeScalarView(decoded.unicodeScalars.filter { $0.properties.generalCategory != .control && $0.properties.generalCategory != .format }))
    }

    private static func alternativeNames(_ content: [UInt8]) throws -> (names: [String], cut: Bool) {
        var wrapper = DERReader(content)
        var extensions = DERReader(try wrapper.next().content)
        var names: [String] = []
        var cut = false
        while !extensions.isAtEnd {
            var fields = DERReader(try extensions.next().content)
            let oid = try fields.next()
            guard oid.content == [0x55, 0x1D, 0x11] else { continue }
            var value = try fields.next()
            if value.tag == 0x01 { value = try fields.next() }    // the critical flag
            var octets = DERReader(value.content)
            var general = DERReader(try octets.next().content)
            while !general.isAtEnd {
                if names.count >= nameLimit { cut = true; break }
                let entry = try general.next()
                // A DNS name has at most 253 characters.
                if entry.tag == 0x82 {
                    if entry.content.count > 253 { cut = true }
                    names.append(text(entry, limit: 253))
                }                                   // dNSName
                if entry.tag == 0x87, entry.content.count == 4 { names.append(entry.content.map(String.init).joined(separator: ".")) }   // IPv4
            }
        }
        return (names, cut)
    }

    /// UTCTime (`YYMMDDHHMMSSZ`) or GeneralizedTime (`YYYYMMDDHHMMSSZ`).
    private static func date(_ element: DERReader.Element) -> Date? {
        var digits = String(decoding: element.content.prefix(24), as: UTF8.self)
        guard digits.hasSuffix("Z") else { return nil }
        digits.removeLast()
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        if element.tag == 0x17 {
            guard digits.count == 12, let year = Int(digits.prefix(2)) else { return nil }
            digits = (year < 50 ? "20" : "19") + digits
        }
        guard digits.count == 14 else { return nil }
        var values: [Int] = []
        var rest = Substring(digits)
        for length in [4, 2, 2, 2, 2, 2] {
            guard let n = Int(rest.prefix(length)) else { return nil }
            values.append(n)
            rest = rest.dropFirst(length)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        let components = DateComponents(year: values[0], month: values[1], day: values[2], hour: values[3], minute: values[4], second: values[5])
        return calendar.date(from: components)
    }
}
