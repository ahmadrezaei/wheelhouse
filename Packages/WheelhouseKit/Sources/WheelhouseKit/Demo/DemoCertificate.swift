import Foundation

/// A syntactically valid certificate for sample data and tests, built from its fields. Its signature is zeros: it is read for its
/// names and dates and can never be used for TLS. The public key is the P-256 base point, so no private key exists for it anywhere.
enum DemoCertificate {
    static func pem(subject: String, issuer: String? = nil, dnsNames: [String], notBefore: Date, notAfter: Date, serial: UInt8 = 1) -> String {
        PEM.encode(label: "CERTIFICATE", der: Data(der(subject: subject, issuer: issuer ?? subject, dnsNames: dnsNames,
                                                         notBefore: notBefore, notAfter: notAfter, serial: serial)))
    }

    static func der(subject: String, issuer: String, dnsNames: [String], notBefore: Date, notAfter: Date, serial: UInt8) -> [UInt8] {
        func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
            let n = content.count
            let length: [UInt8] = n < 128 ? [UInt8(n)] : (n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xFF)])
            return [tag] + length + content
        }
        func sequence(_ parts: [UInt8]...) -> [UInt8] { element(0x30, parts.flatMap { $0 }) }
        func name(_ common: String) -> [UInt8] { sequence(element(0x31, sequence(element(0x06, [0x55, 0x04, 0x03]), element(0x0C, Array(common.utf8))))) }
        func time(_ date: Date) -> [UInt8] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            let text = String(format: "%04d%02d%02d%02d%02d%02dZ", c.year ?? 2000, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
            return element(0x18, Array(text.utf8))
        }
        let ecdsaSHA256 = sequence(element(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let point: [UInt8] = [0x04] + hex("6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296")
            + hex("4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5")
        let publicKey = sequence(sequence(element(0x06, ParsedPrivateKey.ecOID), element(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])),
                                 element(0x03, [0x00] + point))
        var tbs: [UInt8] = element(0xA0, element(0x02, [2])) + element(0x02, [serial]) + ecdsaSHA256 + name(issuer)
        tbs += sequence(time(notBefore), time(notAfter)) + name(subject) + publicKey
        if !dnsNames.isEmpty {
            let names = sequence(dnsNames.flatMap { element(0x82, Array($0.utf8)) })
            tbs += element(0xA3, sequence(sequence(element(0x06, [0x55, 0x1D, 0x11]), element(0x04, names))))
        }
        let signature = element(0x03, [0x00] + sequence(element(0x02, [1]), element(0x02, [1])))
        return sequence(element(0x30, tbs), ecdsaSHA256, signature)
    }

    private static func hex(_ text: String) -> [UInt8] {
        stride(from: 0, to: text.count, by: 2).compactMap { i in
            UInt8(text.dropFirst(i).prefix(2), radix: 16)
        }
    }
}
