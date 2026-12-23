#if os(macOS)
import Foundation

/// What a create (POST) names in its body.
public enum CreatedName: Equatable, Sendable {
    case name(String)
    /// `metadata.generateName` when there is no `metadata.name` (the API server then appends a random suffix).
    case generateName(String)
}

/// Reads the name a Helm create asks for (ARCHITECTURE-MAC section 5.2, "Helm object grant"). Strict: anything ambiguous is nil, which
/// the grant treats as "not covered".
public enum GrantBody {
    /// Bodies of a create under a Helm grant are buffered up to 3 MB (the API server's own default request limit).
    public static let maxCreateBody = 3 * 1024 * 1024

    /// `pathNamespace` is the namespace of the request path; a body that names another one is refused (the API server would too, but
    /// the grant should not depend on that).
    public static func createdName(body: Data?, headers: [HTTPRequestHead.Header], pathNamespace: String?) -> CreatedName? {
        guard let body, !body.isEmpty, body.count <= maxCreateBody else { return nil }
        if headers.contains(where: { $0.name.lowercased() == "content-encoding" }) { return nil }
        guard let type = headers.first(where: { $0.name.lowercased() == "content-type" })?.value else { return nil }
        let media = type.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if media == "application/vnd.kubernetes.protobuf" { return protobufName(body, pathNamespace: pathNamespace) }
        guard media == "application/json", case .object(let root)? = StrictJSON.parse(body) else { return nil }
        guard case .present(.object(let meta)) = member("metadata", in: root) else { return nil }
        let nameMember = member("name", in: meta), generateMember = member("generateName", in: meta), namespaceMember = member("namespace", in: meta)
        if case .ambiguous = nameMember { return nil }
        if case .ambiguous = generateMember { return nil }
        if case .ambiguous = namespaceMember { return nil }
        if let pathNamespace, case .present(let value) = namespaceMember {
            guard case .string(let ns) = value, ns == pathNamespace || ns.isEmpty else { return nil }
        }
        if case .present(let value) = nameMember {
            guard case .string(let name) = value else { return nil }
            if !name.isEmpty { return .name(name) }
        }
        if case .present(let value) = generateMember {
            guard case .string(let prefix) = value, !prefix.isEmpty else { return nil }
            return .generateName(prefix)
        }
        return nil
    }

    // MARK: Protobuf

    /// Helm 4 writes its release records as protobuf: `k8s\0`, then `runtime.Unknown` { 1: type { 1: apiVersion, 2: kind }, 2: object,
    /// 3: contentEncoding, 4: contentType }. Only v1 Secrets and ConfigMaps (the two record stores) are read; every other create helm makes
    /// is JSON. A field that appears twice is refused: decoders differ on which one counts.
    private static func protobufName(_ body: Data, pathNamespace: String?) -> CreatedName? {
        guard body.starts(with: [0x6B, 0x38, 0x73, 0x00]), let unknown = fields(body.dropFirst(4)),
              case .value(let typeBytes?) = single(1, in: unknown), let type = fields(typeBytes),
              text(1, in: type) == "v1", let kind = text(2, in: type), kind == "Secret" || kind == "ConfigMap",
              text(3, in: unknown) == "",
              case .value(let raw?) = single(2, in: unknown), let object = fields(raw),
              case .value(let metaBytes?) = single(1, in: object), let meta = fields(metaBytes),
              let name = text(1, in: meta), let prefix = text(2, in: meta), let namespace = text(3, in: meta) else { return nil }
        if let pathNamespace, !namespace.isEmpty, namespace != pathNamespace { return nil }
        if !name.isEmpty { return .name(name) }
        return prefix.isEmpty ? nil : .generateName(prefix)
    }

    private struct Field { var number: UInt64; var bytes: Data? }
    private enum Single { case value(Data?), repeated }

    /// The fields of one message, or nil when it is malformed. `bytes` is nil for a field that is not length-delimited.
    private static func fields(_ data: Data) -> [Field]? {
        var out: [Field] = [], at = data.startIndex
        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard at < data.endIndex else { return nil }
                let byte = data[at]
                at += 1
                if shift == 63, byte > 1 { return nil }
                value |= UInt64(byte & 0x7F) << UInt64(shift)
                if byte & 0x80 == 0 { return value }
            }
            return nil
        }
        while at < data.endIndex {
            guard let tag = varint(), tag >> 3 > 0, tag >> 3 <= 536_870_911 else { return nil }
            var skip: UInt64 = 0, bytes: Data?
            switch tag & 7 {
            case 0: guard varint() != nil else { return nil }
            case 1: skip = 8
            case 2: guard let n = varint() else { return nil }; skip = n
            case 5: skip = 4
            default: return nil                                                      // groups are not used by Kubernetes
            }
            guard skip <= UInt64(data.endIndex - at) else { return nil }
            let end = at + Int(skip)
            if tag & 7 == 2 { bytes = data[at..<end] }
            at = end
            out.append(Field(number: tag >> 3, bytes: bytes))
        }
        return out
    }

    private static func single(_ number: UInt64, in fields: [Field]) -> Single {
        let found = fields.filter { $0.number == number }
        return found.count > 1 ? .repeated : .value(found.first?.bytes)
    }

    /// The string field, empty when it is absent, nil when it is repeated, of another type or not UTF-8.
    private static func text(_ number: UInt64, in fields: [Field]) -> String? {
        guard fields.contains(where: { $0.number == number }) else { return "" }
        guard case .value(let bytes?) = single(number, in: fields) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    // MARK: JSON

    private enum Member {
        case absent
        case present(StrictJSON.Value)
        /// A duplicate key, or a twin that differs only in case (Go's decoder could read either).
        case ambiguous
    }

    private static func member(_ key: String, in members: [(key: String, value: StrictJSON.Value)]) -> Member {
        let twins = members.filter { RequestClassifier.fold($0.key) == RequestClassifier.fold(key) }
        if twins.isEmpty { return .absent }
        guard twins.count == 1, twins[0].key == key else { return .ambiguous }
        return .present(twins[0].value)
    }
}
#endif
