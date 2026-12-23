import Foundation

/// Reads the certificates of one cluster.
///
/// Secret rule: of a TLS Secret only `tls.crt` is looked at. Each page of the list is reduced to names and parsed public
/// certificates as it arrives; the object, with its private key, is not kept anywhere.
public enum CertificateLoader {
    static let secretCap = 3000
    static let objectCap = 5000
    static let secretType = "kubernetes.io/tls"

    private struct Chain: Sendable {
        var info: CertificateInfo?
        var intermediate: CertificateInfo?
        var problem: String?
    }

    /// Leaf first, plus the earliest-ending other certificate if it ends before the leaf.
    private static func servingChain(_ parse: () throws -> [CertificateInfo]) -> Chain {
        do {
            let all = try parse()
            guard let leaf = all.first else { return Chain(problem: CertificateParseError.noCertificate.message) }
            let earlier = all.dropFirst().filter { $0.notAfter < leaf.notAfter }.min { $0.notAfter < $1.notAfter }
            return Chain(info: leaf, intermediate: earlier)
        } catch {
            return Chain(problem: (error as? CertificateParseError ?? .malformed).message)
        }
    }

    /// A CA bundle has no leaf, and during a rotation it holds the old authority next to the new one: the last one to end counts.
    private static func authority(_ base64: String) -> Chain {
        do {
            return Chain(info: try CertificateParser.certificates(base64PEM: base64).max { $0.notAfter < $1.notAfter })
        } catch {
            return Chain(problem: (error as? CertificateParseError ?? .malformed).message)
        }
    }

    /// Reads one TLS Secret's `tls.crt` out of its raw object.
    private static func secretEntry(_ object: JSONValue) -> CertificateEntry? {
        guard let name = object.value(at: "metadata.name")?.stringValue else { return nil }
        let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
        let chain: Chain
        if let crt = object["data"]?["tls.crt"]?.stringValue, !crt.isEmpty {
            chain = servingChain { try CertificateParser.certificates(base64PEM: crt) }
        } else {
            chain = Chain(problem: "The Secret has no tls.crt.")
        }
        return CertificateEntry(source: .tlsSecret, namespace: namespace, name: name, info: chain.info, intermediate: chain.intermediate, problem: chain.problem)
    }

    // MARK: cert-manager

    struct Managed: Sendable {
        var namespace: String
        var name: String
        var secretName: String
        var entry: CertificateEntry
    }

    static func managed(_ object: JSONValue) -> Managed? {
        guard let name = object.value(at: "metadata.name")?.stringValue else { return nil }
        let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
        let secretName = object.value(at: "spec.secretName")?.stringValue ?? ""
        var names = (object.value(at: "spec.dnsNames")?.arrayValue ?? []).compactMap(\.stringValue)
        names += (object.value(at: "spec.ipAddresses")?.arrayValue ?? []).compactMap(\.stringValue)
        var entry = CertificateEntry(source: .certManager, namespace: namespace, name: name)
        if let notAfter = date(object.value(at: "status.notAfter")) {
            entry.info = CertificateInfo(subject: object.value(at: "spec.commonName")?.stringValue ?? names.first ?? name, dnsNames: names,
                                         issuer: object.value(at: "spec.issuerRef.name")?.stringValue ?? "",
                                         notBefore: date(object.value(at: "status.notBefore")) ?? .distantPast, notAfter: notAfter, selfSigned: false, serial: "")
        } else {
            entry.problem = "Not issued yet."
        }
        return Managed(namespace: namespace, name: name, secretName: secretName, entry: entry)
    }

    private static func date(_ value: JSONValue?) -> Date? {
        value?.stringValue.flatMap { try? Date($0, strategy: .iso8601) }
    }

    // MARK: Uses

    private struct Reference: Sendable {
        var secretNamespace: String
        var secretName: String
        var use: CertificateUse
    }

    private static func ingressReferences(_ object: JSONValue) -> [Reference] {
        let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
        let name = object.value(at: "metadata.name")?.stringValue ?? "?"
        return (object.value(at: "spec.tls")?.arrayValue ?? []).compactMap { tls in
            guard let secret = tls["secretName"]?.stringValue, !secret.isEmpty else { return nil }   // none: the controller's default certificate
            let hosts = (tls["hosts"]?.arrayValue ?? []).compactMap(\.stringValue)
            return Reference(secretNamespace: namespace, secretName: secret, use: CertificateUse(kind: "Ingress", namespace: namespace, name: name, hosts: hosts))
        }
    }

    private static func gatewayReferences(_ object: JSONValue) -> [Reference] {
        let namespace = object.value(at: "metadata.namespace")?.stringValue ?? ""
        let name = object.value(at: "metadata.name")?.stringValue ?? "?"
        return (object.value(at: "spec.listeners")?.arrayValue ?? []).flatMap { listener -> [Reference] in
            let hosts = listener["hostname"]?.stringValue.map { [$0] } ?? []
            return (listener.value(at: "tls.certificateRefs")?.arrayValue ?? []).compactMap { ref in
                guard (ref["kind"]?.stringValue ?? "Secret") == "Secret", (ref["group"]?.stringValue ?? "").isEmpty,
                      let secret = ref["name"]?.stringValue else { return nil }
                return Reference(secretNamespace: ref["namespace"]?.stringValue ?? namespace, secretName: secret,
                                 use: CertificateUse(kind: "Gateway", namespace: namespace, name: name, hosts: hosts))
            }
        }
    }

    // MARK: Load

    public static func load(client: any KubeClientProtocol, clusterID: ClusterID, now: Date = Date()) async -> CertificateReport {
        var entries: [CertificateEntry] = []
        var limitations: [String] = []
        var complete: Set<CertificateSource> = []
        func note(_ what: String, _ reason: String) { limitations.append("\(what) not checked. \(reason)") }

        var discovery: DiscoveryInfo?
        do { discovery = try await client.discovery() } catch { note("cert-manager and Gateways", DrydockReading.reason(error)) }
        func served(_ group: String, _ plural: String) -> ResourceKind? {
            guard let r = discovery?.topLevel.first(where: { $0.group == group && $0.name == plural }), let version = r.version else { return nil }
            return .custom(group: group, version: version, kind: r.kind, plural: plural, namespaced: r.namespaced)
        }

        // cert-manager first: its status gives the dates without reading a Secret's certificate.
        var covered: Set<String> = []
        var managedSecrets: [String: String] = [:]
        if let kind = served("cert-manager.io", "certificates") {
            do {
                let page = try await DrydockReading.pages(kind, client: client, cap: objectCap, keep: managed)
                entries += page.items.map(\.entry)
                for m in page.items { managedSecrets["\(m.namespace)/\(m.secretName)"] = m.entry.id }
                covered = Set(page.items.filter { $0.entry.info != nil }.map { "\($0.namespace)/\($0.secretName)" })
                if page.truncated { limitations.append("Only the first \(objectCap) cert-manager Certificates were read.") } else { complete.insert(.certManager) }
            } catch { note("cert-manager Certificates", DrydockReading.reason(error)) }
        } else if discovery != nil {
            complete.insert(.certManager)
        }
        var secretKeys: Set<String>?
        do {
            let coveredKeys = covered
            let page = try await DrydockReading.pages(.secret, client: client, fieldSelector: "type=\(secretType)", cap: secretCap) { object -> (String, CertificateEntry?) in
                let key = "\(object.value(at: "metadata.namespace")?.stringValue ?? "")/\(object.value(at: "metadata.name")?.stringValue ?? "")"
                // A Secret that a Certificate already describes is not parsed.
                return (key, coveredKeys.contains(key) || object["type"]?.stringValue != secretType ? nil : secretEntry(object))
            }
            entries += page.items.compactMap(\.1)
            if page.truncated {
                limitations.append("Only the first \(secretCap) TLS Secrets were read.")
            } else {
                complete.insert(.tlsSecret)
                secretKeys = Set(page.items.map(\.0))
            }
        } catch { note("TLS Secrets", DrydockReading.reason(error)) }

        var references: [Reference] = []
        do {
            let page = try await DrydockReading.pages(.ingress, client: client, cap: objectCap, keep: ingressReferences)
            references += page.items.flatMap { $0 }
            if page.truncated { limitations.append("Only the first \(objectCap) Ingresses were read.") }
        } catch { note("Ingresses", DrydockReading.reason(error)) }
        if let kind = served("gateway.networking.k8s.io", "gateways") {
            do {
                let page = try await DrydockReading.pages(kind, client: client, cap: objectCap, keep: gatewayReferences)
                references += page.items.flatMap { $0 }
                if page.truncated { limitations.append("Only the first \(objectCap) Gateways were read.") }
            } catch { note("Gateways", DrydockReading.reason(error)) }
        }
        // With Certificates, a reference names the Secret they write, which may differ from their own name.
        // The list above holds TLS Secrets only. A referenced Secret of another type exists, so names (metadata only) are asked
        // for in each namespace with a reference that matched nothing.
        var otherSecrets: Set<String> = []
        var unsure: Set<String> = []
        if let secretKeys {
            let namespaces = Set(references.filter { !secretKeys.contains("\($0.secretNamespace)/\($0.secretName)") }.map(\.secretNamespace)).sorted()
            for (position, namespace) in namespaces.enumerated() {
                do {
                    guard position < 100 else { throw KubeError.unsupported("Too many namespaces.") }
                    let list = try await client.listMetadata(kind: .secret, namespace: namespace, labelSelector: nil, limit: nil)
                    otherSecrets.formUnion(list.items.map { "\(namespace)/\($0.name)" })
                } catch {
                    unsure.insert(namespace)
                    if unsure.count <= 5 { limitations.append("Secret names in \(namespace) not checked. \(DrydockReading.reason(error))") }
                }
            }
            otherSecrets.subtract(secretKeys)
        }
        attach(references, to: &entries, secretKeys: secretKeys, otherSecrets: otherSecrets, unsure: unsure, managedSecrets: managedSecrets)

        entries += await webhookEntries(client, limitations: &limitations, complete: &complete)
        entries += await apiServiceEntries(client, limitations: &limitations, complete: &complete)
        return CertificateReport(clusterID: clusterID, entries: entries, limitations: limitations, completeSources: complete, generatedAt: now)
    }

    /// Links Ingresses and Gateways to the certificate they serve, reports hosts it does not cover, and Secrets that do not exist.
    private static func attach(_ references: [Reference], to entries: inout [CertificateEntry], secretKeys: Set<String>?,
                               otherSecrets: Set<String>, unsure: Set<String>, managedSecrets: [String: String]) {
        var index: [String: Int] = [:]
        for (i, e) in entries.enumerated() where e.source == .tlsSecret { index["\(e.namespace)/\(e.name)"] = i }
        // A Certificate without a parsed Secret stands for the Secret it writes.
        var byID: [String: Int] = [:]
        for (i, e) in entries.enumerated() where e.source == .certManager { byID[e.id] = i }
        for ref in references {
            let key = "\(ref.secretNamespace)/\(ref.secretName)"
            let target = index[key] ?? managedSecrets[key].flatMap { byID[$0] }
            if let target {
                entries[target].usedBy.append(ref.use)
            } else if otherSecrets.contains(key) {
                index[key] = entries.count
                entries.append(CertificateEntry(source: .tlsSecret, namespace: ref.secretNamespace, name: ref.secretName,
                                                problem: "The Secret is not of type kubernetes.io/tls, so it was not read.", usedBy: [ref.use]))
            } else if let secretKeys, !secretKeys.contains(key), !unsure.contains(ref.secretNamespace) {
                index[key] = entries.count
                entries.append(CertificateEntry(source: .missingSecret, namespace: ref.secretNamespace, name: ref.secretName,
                                                problem: "There is no Secret of this name.", usedBy: [ref.use]))
            }
        }
        for i in entries.indices {
            guard let info = entries[i].info else { continue }
            let hosts = Set(entries[i].usedBy.flatMap(\.hosts))
            let unmatched = hosts.filter { !CertificateHosts.covers(info.dnsNames, host: $0) }.sorted()
            // With names left out, a host that matched none of the others may still be covered.
            if info.namesCut { entries[i].unknownHosts = unmatched } else { entries[i].uncoveredHosts = unmatched }
        }
    }

    // MARK: CA bundles

    /// The `caBundle`s of one webhook configuration, one entry per distinct bundle.
    static func webhookBundles(_ object: JSONValue, kind: String) -> [CertificateEntry] {
        let configuration = object.value(at: "metadata.name")?.stringValue ?? "?"
        var seen: Set<String> = []
        var out: [CertificateEntry] = []
        for hook in object["webhooks"]?.arrayValue ?? [] {
            guard let bundle = hook.value(at: "clientConfig.caBundle")?.stringValue, !bundle.isEmpty, seen.insert(bundle).inserted else { continue }
            let chain = authority(bundle)
            let name = "\(kind)/\(configuration)" + (seen.count > 1 ? "#\(seen.count)" : "")
            out.append(CertificateEntry(source: .webhookCA, namespace: "", name: name, info: chain.info, problem: chain.problem))
        }
        return out
    }

    static func apiServiceBundle(_ object: JSONValue) -> CertificateEntry? {
        guard let name = object.value(at: "metadata.name")?.stringValue, let bundle = object.value(at: "spec.caBundle")?.stringValue, !bundle.isEmpty else { return nil }
        let chain = authority(bundle)
        return CertificateEntry(source: .apiServiceCA, namespace: "", name: name, info: chain.info, problem: chain.problem)
    }

    private static func webhookEntries(_ client: any KubeClientProtocol, limitations: inout [String], complete: inout Set<CertificateSource>) async -> [CertificateEntry] {
        var out: [CertificateEntry] = []
        var whole = true
        for kind in [ResourceKind.validatingWebhookConfiguration, .mutatingWebhookConfiguration] {
            do {
                let page = try await DrydockReading.pages(kind, client: client, cap: objectCap) { webhookBundles($0, kind: kind.kind) }
                out += page.items.flatMap { $0 }
                if page.truncated { whole = false; limitations.append("Only part of the \(kind.plural) were read.") }
            } catch {
                whole = false
                limitations.append("\(kind.plural) not checked. \(DrydockReading.reason(error))")
            }
        }
        if whole { complete.insert(.webhookCA) }
        return out
    }

    private static func apiServiceEntries(_ client: any KubeClientProtocol, limitations: inout [String], complete: inout Set<CertificateSource>) async -> [CertificateEntry] {
        do {
            let page = try await DrydockReading.pages(.apiService, client: client, cap: objectCap, keep: apiServiceBundle)
            if page.truncated { limitations.append("Only part of the APIServices were read.") } else { complete.insert(.apiServiceCA) }
            return page.items
        } catch {
            limitations.append("APIServices not checked. \(DrydockReading.reason(error))")
            return []
        }
    }

    // MARK: One certificate again

    public enum Reread: Sendable, Equatable {
        case endsAt(Date)
        /// The object or its certificate is gone.
        case gone
        /// This one could not be read (not permitted, its API not served); others of the cluster may be.
        case unreadable
        /// The cluster as a whole cannot be read now: not reachable, not signed in, no credentials.
        case unavailable
    }

    /// Reads one certificate again, before a notification about it: a renewed one must stay quiet.
    public static func reread(client: any KubeClientProtocol, source: CertificateSource, namespace: String, name: String) async -> Reread {
        do {
            let entry: CertificateEntry?
            switch source {
            case .tlsSecret:
                entry = secretEntry(try await client.getRaw(.secret, name: name, namespace: namespace))
            case .certManager:
                guard let r = try await client.discovery().topLevel.first(where: { $0.group == "cert-manager.io" && $0.name == "certificates" }),
                      let version = r.version else { return .unreadable }
                let kind = ResourceKind.custom(group: "cert-manager.io", version: version, kind: r.kind, plural: r.name, namespaced: true)
                entry = managed(try await client.getRaw(kind, name: name, namespace: namespace))?.entry
            case .webhookCA:
                let base = name.split(separator: "#").first.map(String.init) ?? name
                let parts = base.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return .unreadable }
                let kind: ResourceKind = parts[0] == "MutatingWebhookConfiguration" ? .mutatingWebhookConfiguration : .validatingWebhookConfiguration
                entry = webhookBundles(try await client.getRaw(kind, name: parts[1], namespace: nil), kind: parts[0]).first { $0.name == name }
            case .apiServiceCA:
                entry = apiServiceBundle(try await client.getRaw(.apiService, name: name, namespace: nil))
            case .missingSecret:
                return .gone
            }
            // Read fine, but no date in it any more: the saved date is stale, like that of a deleted object.
            return entry?.endsAt.map(Reread.endsAt) ?? .gone
        } catch let error as KubeError {
            switch error {
            case .notFound: return .gone
            case .unauthorized, .unreachable, .tlsUntrusted, .tlsHandshake, .cancelled: return .unavailable
            default: return .unreadable
            }
        } catch {
            return .unreadable
        }
    }
}
