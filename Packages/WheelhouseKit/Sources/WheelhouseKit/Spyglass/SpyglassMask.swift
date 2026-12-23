import CryptoKit
import Foundation

/// Hides everything that must not reach the screen in a comparison, while keeping the ability to tell whether two hidden
/// values are equal.
///
/// There is no partial masking: a text with any sign of a secret, in it or in its name, is hidden whole, and any other text is
/// shown as it was written. A false hit costs only "different value" in place of the text.
///
/// This is not a guarantee: a secret with no telltale name or shape (`users: {admin: x}`, a password as a bare argument of an
/// unknown command, a UUID) can still be shown, and the pane says so.
///
/// A hidden value is replaced inside the tree by a tag: a NUL byte, a label that may be shown, another NUL and a keyed HMAC of
/// the value. The key is random per launch and never leaves this type, so a tag cannot be checked against guesses. Tags never
/// reach the screen: ``render(_:against:)`` turns every one into a placeholder.
enum SpyglassMask {
    static let placeholder = "••••••••"
    static let differentValue = "(different value)"
    private static let mark: Character = "\u{0}"
    private static let key = SymmetricKey(size: .bits256)
    private static let redactor = Redactor()

    /// `type` is part of what is compared, so that the number 1 and the text "1" are not the same hidden value.
    static func tag(_ value: String, label: String = "", type: String = "string") -> String {
        let digest = HMAC<SHA256>.authenticationCode(for: Data("\(type)\u{0}\(value)".utf8), using: key)
        return "\(mark)\(label)\(mark)" + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isTag(_ s: String) -> Bool { s.first == mark }

    // MARK: Signs

    /// The names that say a value is secret: the two rules the rest of the app uses, and the signs looked for in any text.
    static func isSensitiveName(_ name: String) -> Bool {
        Redactor.isSensitiveName(name) || HelmValuesMask.isSensitiveKey(name) || matches(words, name)
    }

    /// Words, flags and hash shapes that come with secrets. Deliberately broad.
    private static let words = try! NSRegularExpression(pattern: [
        "pass", "pwd", "pw", "psk", "secret", "token", "jwt", "cred", "cookie", "auth", "bearer", "dsn", "webhook", "salt", "signature", "certificate",
        "(?:api|access|private|account|sign|signing|encrypt|encryption|master|license|hmac)[ _.-]?key", "[_-]key\\b", "sharedaccess",
        "conn(?:ection)?[ _.-]?str", "BEGIN [A-Z0-9 ]*(?:KEY|CERTIFICATE)", "identified by", "hooks\\.slack\\.com", "userlist", "\\.acl\\b",
        "--?key\\b", "[?&]key=", "hooks?/[^/\\s]{8,}", "/services/T[A-Z0-9]*/",
        // Payment and API keys that carry their own prefix.
        "(?:sk|rk|pk)_(?:live|test)_", "\\bsk-[A-Za-z0-9_-]{16,}",
        // `user%password`, the form smbclient takes.
        "\\b[A-Za-z][A-Za-z0-9._-]*%[^\\s%{}\"']+", "--user\\b", "\\$(?:apr1|2[aby]|[156])\\$",
        // The short flags that take a password or a user, alone or with the value attached.
        "(?-i:(?:^|[\\s\"'\\[,=])-[puakPwU])",
    ].joined(separator: "|"), options: .caseInsensitive)

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Whether free text shows any sign of holding a secret.
    static func carriesSecret(_ text: String) -> Bool {
        matches(words, text) || redactor.redact(text) != text || hasUserInfo(text) || hasRandomString(text)
    }

    /// `u:p@host` in any form: an address with or without a scheme, `u:p@tcp(h)/db`, `user/password@//host`.
    private static func hasUserInfo(_ text: String) -> Bool {
        guard text.contains("@") else { return false }
        return text.split { $0.isWhitespace || $0 == "\"" || $0 == "'" }.contains { word in
            word.lastIndex(of: "@").map { word[..<$0].contains { $0 == ":" || $0 == "/" } } ?? false
        }
    }

    /// A long run that looks generated rather than written.
    private static func hasRandomString(_ text: String) -> Bool {
        text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || "+/=_-".contains($0))) }.contains { run in
            guard run.count >= 20, run.contains(where: \.isNumber), run.contains(where: \.isLetter) else { return false }
            let mixed = run.contains(where: \.isUppercase) && run.contains(where: \.isLowercase)
            let hex = run.count >= 32 && run.allSatisfy(\.isHexDigit)
            let counts = run.reduce(into: [Character: Int]()) { $0[$1, default: 0] += 1 }
            let entropy = counts.values.reduce(0.0) { sum, n in
                let share = Double(n) / Double(run.count)
                return sum - share * log2(share)
            }
            return (mixed && entropy > 3.5) || (hex && entropy > 3) || (run.count >= 32 && entropy > 4)
        }
    }

    // MARK: Objects

    static func mask(_ object: JSONValue) -> JSONValue {
        if object["kind"]?.stringValue == "Secret" { return secret(object) }
        guard object["kind"]?.stringValue == "ConfigMap" else { return walk(object) }
        var rest = object
        rest["data"] = nil
        rest["binaryData"] = nil
        var out = walk(rest)
        if let data = object["data"] { out["data"] = walk(data, free: true) }
        if case .object(let data)? = object["binaryData"] {
            out["binaryData"] = .object(data.mapValues { .string(tag($0.stringValue ?? "", label: "binary ")) })
        }
        return out
    }

    /// Helm values: every name and every string in them is somebody's free choice.
    static func maskValues(_ value: JSONValue) -> JSONValue { walk(value, free: true) }

    /// Only the key names, the type and the identity survive. `stringData` is folded into `data` the way the server does it.
    private static func secret(_ object: JSONValue) -> JSONValue {
        var data: [String: JSONValue] = [:]
        for (key, value) in object["data"]?.objectValue ?? [:] { data[key] = .string(tag(value.stringValue ?? "")) }
        for (key, value) in object["stringData"]?.objectValue ?? [:] {
            data[key] = .string(tag(Data((value.stringValue ?? "").utf8).base64EncodedString()))
        }
        var metadata: [String: JSONValue] = [:]
        let old = object["metadata"]?.objectValue ?? [:]
        metadata["name"] = old["name"]
        metadata["namespace"] = old["namespace"]
        metadata["labels"] = old["labels"].map { walk($0, identifier: true) }
        if case .object(let annotations)? = old["annotations"] {
            let kept = annotations.filter { $0.key != SpyglassNormalizer.lastApplied }
            if !kept.isEmpty { metadata["annotations"] = .object(kept.mapValues { .string(tag($0.stringValue ?? "")) }) }
        }
        var out: [String: JSONValue] = ["kind": "Secret", "metadata": .object(metadata), "data": .object(data)]
        out["apiVersion"] = object["apiVersion"]
        out["type"] = object["type"]
        out["immutable"] = object["immutable"]
        return .object(out)
    }

    /// Fields of a Kubernetes object that name something. They are hidden only for a token or an address with a password,
    /// so that `secretName: db-secret` stays readable.
    private static let identifiers: Set<String> = [
        "apiVersion", "kind", "name", "namespace", "generateName", "uid", "image", "type", "key", "mountPath", "subPath",
        "host", "hosts", "claimName", "secretName", "serviceName", "serviceAccount", "serviceAccountName", "ingressClassName",
        "storageClassName", "labels", "matchLabels", "selector", "ownerReferences",
    ]

    /// Maps whose entries a driver reads as it likes, credentials included.
    private static let freeMaps: Set<String> = ["annotations", "options", "volumeAttributes"]

    /// A text that only names something (a chart, a version), hidden under the same rule as the other naming fields.
    static func naming(_ text: String) -> JSONValue { walk(.string(text), identifier: true) }

    /// A map key that is itself a secret.
    private static func looksLikeToken(_ key: String) -> Bool {
        key.first == mark || redactor.redact(key) != key || hasRandomString(key) || hasUserInfo(key)
            || key.range(of: "^(sk|rk|pk)_(live|test)_|^sk-[A-Za-z0-9_-]{16,}", options: .regularExpression) != nil
    }

    /// - Parameters:
    ///   - free: names and texts here are free choice (ConfigMap data, annotations, Helm values).
    ///   - identifier: the text names something.
    ///   - hidden: something above already said this is secret.
    private static func walk(_ value: JSONValue, free: Bool = false, identifier: Bool = false, hidden: Bool = false) -> JSONValue {
        switch value {
        case .object(let object):
            // `name: DB_PASSWORD` or `key: DB_PASSWORD` next to `value:`.
            let namedSecret = ["name", "key"].contains { object[$0]?.stringValue.map(isSensitiveName) ?? false }
            return .object(object.reduce(into: [:]) { out, pair in
                let (name, child) = pair
                let isText = child.stringValue != nil
                let childFree = free || freeMaps.contains(name)
                // Under something secret the names of the entries can be the secrets.
                let shownName = hidden || looksLikeToken(name) ? tag(name) : name
                out[shownName] = walk(child, free: childFree,
                                      identifier: !childFree && (identifier || identifiers.contains(name)),
                                      hidden: hidden || (namedSecret && name == "value") || (free && isSensitiveName(name))
                                        || (!free && isText && Redactor.isSecretFieldName(name)))
            })
        case .array(let items):
            // One sign in any element hides a list of words whole: a flag and its value are two elements.
            let words = items.compactMap(\.stringValue)
            if !hidden, !identifier, words.count == items.count, words.contains(where: carriesSecret) { return .string(tag(value.jsonString(), type: "list")) }
            return .array(items.map { walk($0, free: free, identifier: identifier, hidden: hidden) })
        case .string(let s):
            guard !s.isEmpty else { return value }
            // Input is never taken to be a tag: a text that looks like one is hidden like any other secret.
            let secretive = s.first == mark || hidden || (identifier ? redactor.redact(s) != s || (s.contains("://") && hasUserInfo(s)) : carriesSecret(s))
            return secretive ? .string(tag(s)) : value
        case .int, .double:
            if !hidden { return value }
            if case .int = value { return .string(tag(value.jsonString(), type: "int")) }
            return .string(tag(value.jsonString(), type: "double"))
        default:
            return value
        }
    }

    // MARK: Display

    /// Turns every tag into a placeholder. With `against` (the other side), a hidden value that has no equal there says so.
    static func render(_ value: JSONValue, against other: JSONValue?) -> JSONValue {
        switch value {
        case .object(let object):
            let others = other?.objectValue
            var out: [String: JSONValue] = [:]
            var hiddenKeys = 0
            for name in object.keys.sorted() {
                var shown = name
                if isTag(name) {
                    // Numbered, or two hidden names would become one entry.
                    hiddenKeys += 1
                    shown = "\(placeholder) \(hiddenKeys)"
                    if let others, others[name] == nil { shown += " " + differentValue }
                }
                out[shown] = render(object[name] ?? .null, against: others?[name])
            }
            return .object(out)
        case .array(let items):
            let others = other?.arrayValue ?? []
            return .array(items.enumerated().map { index, item in
                let match: JSONValue?
                if let id = identity(item) { match = others.first { identity($0) == id } }
                else { match = index < others.count ? others[index] : nil }
                return render(item, against: match)
            })
        case .string(let s):
            // Against something of another shape (a list beside a hidden list), it is a different value too.
            return .string(renderText(s, against: other.map { $0.stringValue ?? "" }))
        default:
            return value
        }
    }

    /// What makes two list entries "the same one": a name, a mount path or a port number.
    static func identity(_ value: JSONValue) -> String? {
        if let name = value["name"]?.stringValue { return "n:\(name)" }
        if let path = value["mountPath"]?.stringValue { return "m:\(path)" }
        if let port = value["containerPort"]?.intValue ?? value["port"]?.intValue { return "p:\(port)" }
        return nil
    }

    static func renderText(_ text: String, against other: String?) -> String {
        guard isTag(text) else { return text }
        let shown = String(text.dropFirst().prefix { $0 != mark }) + placeholder
        guard let other, other != text else { return shown }
        return shown + " " + differentValue
    }
}
