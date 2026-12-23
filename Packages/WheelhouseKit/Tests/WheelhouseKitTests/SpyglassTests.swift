import Foundation
import Testing
@testable import WheelhouseKit

/// Fixture values are assembled at run time so no file holds anything shaped like a secret.
private enum Fixture {
    static let first = ["alpha", "one", "value"].joined(separator: "-")
    static let second = ["beta", "two", "value"].joined(separator: "-")
    static func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

    static func secret(_ value: String, stringData: Bool = false) -> JSONValue {
        var out: JSONValue = ["apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                              "metadata": ["name": "db", "namespace": "a", "annotations":
                                [.init("kubectl.kubernetes.io/last-applied-configuration"): .string("{\"data\":{\"password\":\"\(b64(value))\"}}"),
                                 "note": .string(value)]]]
        out[stringData ? "stringData" : "data"] = ["password": .string(stringData ? value : b64(value))]
        return out
    }

    static func deployment(namespace: String, image: String, env: [(String, String)], replicas: Int = 2, extra: [String: JSONValue] = [:]) -> JSONValue {
        var container: [String: JSONValue] = [
            "name": "api", "image": .string(image),
            "env": .array(env.map { ["name": .string($0.0), "value": .string($0.1)] }),
            "resources": ["requests": ["cpu": "100m", "memory": "128Mi"]],
        ]
        for (k, v) in extra { container[k] = v }
        return ["apiVersion": "apps/v1", "kind": "Deployment",
                "metadata": ["name": "api", "namespace": .string(namespace), "uid": .string(UUID().uuidString), "resourceVersion": "9"],
                "spec": ["replicas": .int(replicas), "template": ["metadata": ["labels": ["app": "api", "pod-template-hash": .string(namespace)]],
                                                                  "spec": ["containers": [.object(container)]]]],
                "status": ["readyReplicas": 1]]
    }
}

private extension String {
    /// A dictionary key that is too long to read inline.
    init(_ key: String) { self = key }
}

@Suite("Spyglass")
struct SpyglassTests {
    private let strict = SpyglassOptions(ignoreEnvironment: false)
    private let loose = SpyglassOptions()

    private func visible(_ a: SpyglassDocument, _ b: SpyglassDocument) -> String {
        let y = SpyglassDocument.yaml(a, b, options: loose)
        return y.left + y.right + SpyglassDocument.summary(a, b, options: loose) + SpyglassDocument.differences(a, b, options: loose).joined()
    }

    private func noLeak(_ text: String, _ values: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for value in values.flatMap({ [$0, Fixture.b64($0)] }) {
            #expect(!text.contains(value), "\(text)", sourceLocation: sourceLocation)
        }
        #expect(!text.contains("\u{0}"), sourceLocation: sourceLocation)
        #expect(text.range(of: "[0-9a-f]{16}", options: .regularExpression) == nil, "a digest: \(text)", sourceLocation: sourceLocation)
    }

    @Test func secretsSayOnlySameOrDifferent() {
        let a = SpyglassDocument(object: Fixture.secret(Fixture.first))
        let same = SpyglassDocument(object: Fixture.secret(Fixture.first, stringData: true))
        let other = SpyglassDocument(object: Fixture.secret(Fixture.second))
        #expect(SpyglassDocument.secretKeys(a, same)?.map(\.state) == [.same])
        #expect(SpyglassDocument.secretKeys(a, other)?.map(\.state) == [.different])
        #expect(!SpyglassDocument.same(a, other, options: loose))
        let text = visible(a, other)
        noLeak(text, [Fixture.first, Fixture.second])
        #expect(text.contains("different value") && text.contains("password"))
        #expect(!text.contains("last-applied"))
        #expect(SpyglassDocument.secretKeys(a, nil)?.map(\.state) == [.onlyLeft])
    }

    @Test func secretLookingEnvironmentValuesAreMasked() {
        let a = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [("DB_PASSWORD", Fixture.first), ("LOG", "info")]))
        let b = SpyglassDocument(object: Fixture.deployment(namespace: "b", image: "api:1", env: [("DB_PASSWORD", Fixture.second), ("LOG", "info")]))
        let text = visible(a, b)
        noLeak(text, [Fixture.first, Fixture.second])
        #expect(text.contains("info") && text.contains("(different value)"))
        #expect(SpyglassDocument.differences(a, b, options: loose) == ["Environment: DB_PASSWORD"])
        let equal = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [("DB_PASSWORD", Fixture.first), ("LOG", "info")]))
        #expect(SpyglassDocument.same(a, equal, options: loose))
    }

    @Test func contentThatIsSecretIsMaskedWhateverItIsCalled() {
        let url = "postgres://app:" + Fixture.first + "@db.internal/app"
        let conf = "level: info\nclient_secret: " + Fixture.second + "\nport: 8"
        let map: JSONValue = ["apiVersion": "v1", "kind": "ConfigMap", "metadata": ["name": "c"],
                              "data": ["DATABASE": .string(url), "app.yaml": .string(conf), "API_TOKEN": .string(Fixture.second)]]
        let doc = SpyglassDocument(object: map)
        let text = visible(doc, doc)
        noLeak(text, [Fixture.first, Fixture.second])
        // One sign hides the whole value.
        #expect(!text.contains("level: info") && text.contains("app.yaml: ••••••••"))
        let flags = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [],
                                                                 extra: ["args": ["--api-token", .string(Fixture.first), "--verbose"]]))
        noLeak(visible(flags, flags), [Fixture.first])
        #expect(!visible(flags, flags).contains("--verbose"))
    }

    private func configMap(_ data: [String: String]) -> SpyglassDocument {
        SpyglassDocument(object: ["apiVersion": "v1", "kind": "ConfigMap", "metadata": ["name": "c"], "data": .object(data.mapValues { .string($0) })])
    }

    /// Each form is shown alone and against a changed value: neither text may appear, and the difference must still be seen.
    private func hidden(_ a: SpyglassDocument, _ b: SpyglassDocument, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let text = visible(a, b) + visible(b, a)
        noLeak(text, [Fixture.first, Fixture.second], sourceLocation: sourceLocation)
        #expect(!SpyglassDocument.same(a, b, options: loose), "\(name)", sourceLocation: sourceLocation)
        #expect(text.contains("(different value)"), "\(name): \(text)", sourceLocation: sourceLocation)
    }

    @Test func configMapTextsAreHiddenWhole() {
        let forms: [(String, (String) -> String)] = [
            ("a.conf", { "port 6379\nrequirepass ab:\($0)" }), ("a.conf", { "requirepass \($0)" }),
            ("a.sql", { "ALTER USER u WITH PASSWORD 'a:\($0)';" }), ("a.sql", { "CREATE USER u IDENTIFIED BY '\($0)';" }),
            ("a.xml", { "<c>\n <property name=\"password\" value=\"\($0)\"/>\n</c>" }),
            ("a.xml", { "<c>\n<password>\n\($0)\n</password>\n</c>" }),
            ("a.ini", { "[db]\npwd = \($0)" }), ("a.properties", { "a=b\nconn=Server=db;Uid=sa;Pwd=\($0);" }),
            ("a.ini", { "JWT = \($0)" }), ("a.ini", { "CREDS=\($0)" }), ("a.ini", { "COOKIE: \($0)" }), ("a.ini", { "password =\n\($0)" }),
            ("a.yaml", { "key: DB_PASSWORD\nvalue: \($0)" }), ("a.json", { "{\"key\":\"db_password\",\"value\":\"\($0)\"}" }),
            ("a.tpl", { "{{ if x }}\n- name: DB_PASSWORD\n  value: \($0)\n{{ end }}" }),
            ("a.yaml", { "db:\n  password: &p \($0)\nother: *p" }), (".env", { "A=b\r\nDB_PASSWORD=\"abc\r\n\($0)\"" }),
            ("a.hcl", { "a {\n  token = <<EOT\n\($0)\nEOT\n}" }),
            ("a.sh", { "mysql -u root -p\($0) db" }), ("a.sh", { "sshpass -p \($0) ssh h" }), ("a.sh", { "redis-cli -a \($0) ping" }),
            ("a.sh", { "curl -uuser:\($0) h" }), ("a.sh", { "curl --user=user:\($0) h" }), ("a.sh", { "app --password -\($0)" }),
            ("a.txt", { "DB_URL=u:\($0)@tcp(h)/db" }), ("a.txt", { "url=u:p/\($0)@h/db" }), ("a.txt", { "jdbc:oracle:thin:u/\($0)@h:1521:x" }),
            ("a.txt", { "url: https://hooks.slack.com/services/T0/B0/\($0)" }),
            (".pgpass", { "h:5432:d:u:\($0)" }), ("userlist.txt", { "\"admin\" \"\($0)\"" }), ("htpasswd", { "admin:$apr1$\($0)" }),
        ]
        for (key, form) in forms { hidden(configMap([key: form(Fixture.first)]), configMap([key: form(Fixture.second)]), form("X")) }
    }

    @Test func generatedLookingStringsAreHidden() {
        // Built here, so nothing in this file is shaped like a key.
        let random = String((0..<40).map { Array("aB3dE5gH7jK9mN1pQ2rS4tU6vW8xYzCfLnZ0")[($0 * 7) % 36] })
        #expect(SpyglassMask.carriesSecret("id " + random))
        #expect(SpyglassMask.carriesSecret(String(repeating: "0123456789abcdef", count: 2)))
        for plain in ["my-service.default.svc.cluster.local:8080", "registry.example.com/team/api:1.2", "level: info\nport: 8080"] {
            #expect(!SpyglassMask.carriesSecret(plain), "\(plain)")
        }
    }

    @Test func shownTextIsComparedAsWritten() {
        let pairs = [("a: 1.10", "a: 1.1"), ("m: 0644", "m: 420"), ("m: yes", "m: true"), ("m: \"1\"", "m: 1"), ("a: 1 # one", "a: 1 # two"),
                     ("a=1\nb=2", "a=1\r\nb=2"), ("a=1\r\nb=2", "a=1\rb=2"), ("a: 1\na: 2", "a: 3\na: 2"), ("m: 1", "m: 1\n\n")]
        for prefix in ["", "password: x\n"] {
            for (x, y) in pairs {
                let a = configMap(["a.yaml": prefix + x]), b = configMap(["a.yaml": prefix + y])
                #expect(!SpyglassDocument.same(a, b, options: loose), "\(x) / \(y)")
                let shown = SpyglassDocument.yaml(a, b, options: loose)
                #expect(shown.left != shown.right, "\(x) / \(y)")
            }
        }
        #expect(SpyglassDocument.yaml(configMap(["a": "m: 0644 # mode"]), nil, options: loose).left.contains("m: 0644 # mode"))
    }

    @Test func oneSignHidesAWholeArgumentList() {
        let forms: [(String) -> [String]] = [
            { ["--db-pass=\($0)"] }, { ["--basic-auth=user:\($0)"] }, { ["--dsn=\($0)"] }, { ["-token", $0] }, { ["-p", $0] },
            { ["-a", $0] }, { ["-k", $0] }, { ["-uuser:\($0)"] }, { ["--user=user:\($0)"] }, { ["--user", "user:\($0)"] }, { ["--password", "-\($0)"] },
            { ["DB_PASSWORD=\($0)"] }, { ["sh", "-c", "app --password \($0)"] }, { ["mysql -p\($0)"] }, { ["redis://:\($0)@cache:6379"] },
            { ["--db", "u:\($0)@tcp(h)/db"] }, { ["curl", "-H", "X-Api-Key:\($0)"] },
        ]
        for (index, form) in forms.enumerated() {
            for field in ["args", "command"] {
                func object(_ value: String) -> SpyglassDocument {
                    SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [], extra: [field: .array(form(value).map { .string($0) })]))
                }
                hidden(object(Fixture.first), object(Fixture.second), "\(field) \(index)")
            }
        }
    }

    @Test func environmentAndAnnotationsByNameOrValue() {
        for name in ["MYSQL_PWD", "JWT", "CREDS", "COOKIE", "SIGNING_KEY", "REDIS_AUTH", "DB_PASS"] {
            func object(_ value: String) -> SpyglassDocument { SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [(name, value)])) }
            hidden(object(Fixture.first), object(Fixture.second), name)
        }
        for form in ["u:\(Fixture.first)@tcp(h)/db", "Server=x;Pwd=\(Fixture.first)"] {
            let doc = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [("CONN", form)]))
            noLeak(visible(doc, doc), [Fixture.first])
        }
        func service(_ value: String) -> SpyglassDocument {
            SpyglassDocument(object: ["kind": "Service", "metadata": ["name": "s", "annotations": ["a/snippet": .string("x;\nrequirepass \(value);")]]])
        }
        hidden(service(Fixture.first), service(Fixture.second), "annotation")
    }

    @Test func namesOfSecretsStayReadable() {
        let doc = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "auth-service:1", env: [], extra: [
            "envFrom": [["secretRef": ["name": "db-secret"]]],
        ]))
        let text = SpyglassDocument.yaml(doc, nil, options: loose).left
        #expect(text.contains("db-secret") && text.contains("auth-service:1"), "\(text)")
    }

    @Test func moreFlagsKeysAndPasswordForms() {
        let commands: [(String) -> [String]] = [
            { ["sqlcmd", "-U", "sa", "-P", $0] }, { ["ldapsearch", "-w", $0] }, { ["sqlplus", "system/\($0)@//h"] },
            { ["smbclient", "-U", "bob%\($0)"] }, { ["mount", "bob%\($0)"] },
        ]
        for (index, form) in commands.enumerated() {
            func object(_ value: String) -> SpyglassDocument {
                let exec: JSONValue = ["exec": ["command": .array(form(value).map { .string($0) })]]
                return SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [], extra: ["livenessProbe": exec]))
            }
            hidden(object(Fixture.first), object(Fixture.second), "command \(index)")
        }
        for line in ["bindpw", "rootpw", "LDAP_BINDPW", "adminPw", "psk="] {
            hidden(configMap(["a.conf": "\(line) \(Fixture.first)"]), configMap(["a.conf": "\(line) \(Fixture.second)"]), line)
        }
        func env(_ value: String) -> SpyglassDocument { SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [("LDAP_BINDPW", value)])) }
        hidden(env(Fixture.first), env(Fixture.second), "env")
    }

    @Test func secretPathsAreHiddenAndOrdinaryOnesShown() {
        let forms: [(String) -> String] = [
            { "/hook/\($0)" }, { "/x?key=\($0)" }, { "/x?auth=\($0)" }, { "/x?pwd=\($0)" }, { "/services/T0/B0/\($0)" },
        ]
        for form in forms {
            func probe(_ value: String) -> SpyglassDocument {
                SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1", env: [], extra: ["livenessProbe": ["httpGet": ["path": .string(form(value))]]]))
            }
            func ingress(_ value: String) -> SpyglassDocument {
                SpyglassDocument(object: ["kind": "Ingress", "metadata": ["name": "i"], "spec": ["rules": [["http": ["paths": [["path": .string(form(value))]]]]]]])
            }
            hidden(probe(Fixture.first), probe(Fixture.second), form("probe"))
            hidden(ingress(Fixture.first), ingress(Fixture.second), form("ingress"))
        }
        for path in ["/healthz", "/api/v1/users"] {
            let doc = SpyglassDocument(object: ["kind": "Ingress", "metadata": ["name": "i"], "spec": ["path": .string(path)]])
            #expect(SpyglassDocument.yaml(doc, nil, options: loose).left.contains(path))
        }
    }

    @Test func secretMapKeysAreHidden() {
        let live = ["sk", "live", ""].joined(separator: "_")
        func release(_ values: JSONValue) -> SpyglassDocument { SpyglassDocument(release: "r", chart: "c", version: "1", appVersion: nil, values: values) }
        let forms: [(String) -> JSONValue] = [
            { ["tokens": .object([$0: true, "other-" + $0: true])] }, { ["apiKeys": .object([live + $0: ["n": 1]])] },
            { ["plans": .object([live + $0: "gold"])] },
        ]
        for (index, form) in forms.enumerated() {
            let a = release(form(Fixture.first)), b = release(form(Fixture.second))
            let text = visible(a, b) + visible(b, a)
            noLeak(text, [Fixture.first, Fixture.second])
            #expect(!SpyglassDocument.same(a, b, options: loose), "form \(index)")
            #expect(text.contains("(different value)"), "\(text)")
        }
        let two = SpyglassDocument.yaml(release(forms[0](Fixture.first)), nil, options: loose).left
        #expect(two.contains("•••••••• 1") && two.contains("•••••••• 2"), "\(two)")
    }

    @Test func driverOptionsAreFreeText() {
        for source in [["flexVolume", "options"], ["csi", "volumeAttributes"]] {
            for name in ["cifsPass", "accountKey", "pwd"] {
                func object(_ value: String) -> SpyglassDocument {
                    SpyglassDocument(object: ["kind": "Deployment", "metadata": ["name": "d"], "spec": ["template": ["spec": ["volumes": [
                        ["name": "v", .init(source[0]): [.init(source[1]): [.init(name): .string(value)]]]]]]]])
                }
                hidden(object(Fixture.first), object(Fixture.second), name)
            }
        }
    }

    @Test func aValueShapedLikeATagIsNotShown() {
        func map(_ value: String) -> SpyglassDocument { configMap(["a": "\u{0}" + value + "\u{0}00"]) }
        hidden(map(Fixture.first), map(Fixture.second), "tag-shaped")
        let doc = SpyglassDocument(release: "r", chart: "\u{0}\(Fixture.first)\u{0}00", version: "1", appVersion: nil, values: [:])
        noLeak(SpyglassDocument.summary(doc, doc, options: loose) + SpyglassDocument.yaml(doc, nil, options: loose).left, [Fixture.first])
    }

    @Test func theTypeOfAHiddenValueCounts() {
        func release(_ values: JSONValue) -> SpyglassDocument { SpyglassDocument(release: "r", chart: "c", version: "1", appVersion: nil, values: values) }
        #expect(!SpyglassDocument.same(release(["token": 1]), release(["token": "1"]), options: loose))
        #expect(SpyglassDocument.same(release(["token": 1]), release(["token": 1]), options: loose))
        let list: JSONValue = ["--password", "x"]
        #expect(!SpyglassDocument.same(release(["args": list]), release(["args": .string(list.jsonString())]), options: loose))
    }

    @Test func helmStringsAndPairsAreHidden() {
        let forms: [(String) -> JSONValue] = [
            { ["extraArgs": ["--password", .string($0)]] }, { ["cmd": .string("app --password \($0)")] },
            { ["env": [["key": "DB_PASSWORD", "value": .string($0)]]] }, { ["env": [["name": "MYSQL_PWD", "value": .string($0)]]] },
            { ["env": ["JWT": .string($0)]] }, { ["file": .string("requirepass \($0)")] }, { ["url": .string("u:\($0)@tcp(h)/d")] },
            { ["hook": .string("https://hooks.slack.com/services/T/B/\($0)")] },
        ]
        for (index, form) in forms.enumerated() {
            func release(_ value: String) -> SpyglassDocument {
                SpyglassDocument(release: "r", chart: "c", version: "1.0.0", appVersion: nil, values: form(value))
            }
            hidden(release(Fixture.first), release(Fixture.second), "helm \(index)")
        }
    }

    @Test func helmValuesAreMasked() {
        let a = SpyglassDocument(release: "r", chart: "redis", version: "1.0.0", appVersion: "7",
                                 values: ["auth": ["password": .string(Fixture.first)], "replicas": 1])
        let b = SpyglassDocument(release: "r", chart: "redis", version: "1.1.0", appVersion: "7",
                                 values: ["auth": ["password": .string(Fixture.second)], "replicas": 1])
        noLeak(visible(a, b), [Fixture.first, Fixture.second])
        #expect(SpyglassDocument.differences(a, b, options: loose) == ["Chart version", "Values"])
        #expect(SpyglassDocument.summary(a, b, options: loose) == "redis-1.0.0 → redis-1.1.0 · values differ")
    }

    @Test func environmentDifferencesCanBeIgnored() {
        var left = Fixture.deployment(namespace: "a", image: "registry.a.example/team/api:1.2", env: [])
        left.setValue("Helm", at: "metadata.labels.marker")
        left["metadata"]?["labels"] = ["app.kubernetes.io/managed-by": "Helm", "helm.sh/chart": "api-1"]
        let right = Fixture.deployment(namespace: "b", image: "registry.b.example:5000/team/api:1.2", env: [])
        let a = SpyglassDocument(object: left), b = SpyglassDocument(object: right)
        #expect(SpyglassDocument.same(a, b, options: loose))
        #expect(!SpyglassDocument.same(a, b, options: strict))
        #expect(SpyglassNormalizer.withoutRegistry("docker.io/library/nginx:1") == "nginx:1")
        #expect(SpyglassNormalizer.withoutRegistry("localhost/x:2") == "x:2")
        #expect(SpyglassNormalizer.withoutRegistry("team/x:2") == "team/x:2")
    }

    @Test func serverDefaultsAndAssignedAddressesDoNotCount() {
        let bare: JSONValue = ["apiVersion": "v1", "kind": "Service", "metadata": ["name": "s"],
                               "spec": ["ports": [["port": 80]], "selector": ["app": "a"]]]
        let server: JSONValue = ["apiVersion": "v1", "kind": "Service", "metadata": ["name": "s", "uid": "u"],
                                 "spec": ["ports": [["port": 80, "targetPort": 80, "protocol": "TCP", "nodePort": 31000]], "selector": ["app": "a"],
                                          "type": "ClusterIP", "clusterIP": "10.0.0.1", "clusterIPs": ["10.0.0.1"], "ipFamilies": ["IPv4"],
                                          "ipFamilyPolicy": "SingleStack", "sessionAffinity": "None", "internalTrafficPolicy": "Cluster"],
                                 "status": ["loadBalancer": [:]]]
        #expect(SpyglassDocument.same(SpyglassDocument(object: bare), SpyglassDocument(object: server), options: loose))
        // Strict mode still shows which address families the cluster gave it.
        #expect(!SpyglassDocument.same(SpyglassDocument(object: bare), SpyglassDocument(object: server), options: strict))
        let headless: JSONValue = ["apiVersion": "v1", "kind": "Service", "metadata": ["name": "s"], "spec": ["clusterIP": "None"]]
        #expect(SpyglassNormalizer.base(headless).value(at: "spec.clusterIP") == "None")
    }

    @Test func aDifferingSidecarIsNamed() {
        func two(_ image: String) -> SpyglassDocument {
            var object = Fixture.deployment(namespace: "a", image: "api:1", env: [])
            object.setValue(.array([["name": "api", "image": "api:1"], ["name": "proxy", "image": .string(image)]]), at: "spec.template.spec.containers")
            return SpyglassDocument(object: object)
        }
        #expect(SpyglassDocument.summary(two("proxy:1"), two("proxy:2"), options: loose).hasSuffix("also differs: proxy"))
    }

    @Test func theWorkloadSummaryNamesWhatChanged() {
        let a = SpyglassDocument(object: Fixture.deployment(namespace: "a", image: "api:1.0", env: [("A", "1")]))
        let b = SpyglassDocument(object: Fixture.deployment(namespace: "b", image: "api:1.1", env: [("A", "2")], replicas: 3))
        #expect(SpyglassDocument.summary(a, b, options: loose) == "1.0 → 1.1 · replicas 2 → 3 · cpu 100m · memory 128Mi · env A")
        #expect(SpyglassDocument.differences(a, b, options: loose) == ["Replicas: 2 → 3", "Image: api:1.0 → api:1.1", "Environment: A"])
    }
}

@Suite("Spyglass loader")
struct SpyglassLoaderTests {
    private func list(_ items: [JSONValue], continueToken: String? = nil) -> FakeResponse {
        var metadata: [String: JSONValue] = ["resourceVersion": "1"]
        if let continueToken { metadata["continue"] = .string(continueToken) }
        return .json(["apiVersion": "v1", "kind": "List", "metadata": .object(metadata), "items": .array(items)])
    }

    private func named(_ name: String) -> JSONValue { ["metadata": ["name": .string(name), "namespace": "a"], "data": [:]] }

    private func handler(secretsForbidden: Bool = false) -> FakeAPI.Handler {
        let value = Fixture.b64(Fixture.first)
        return { [self] request in
            if request.accept?.contains("PartialObjectMetadataList") == true { return .json(helmMetadataPage([])) }
            if request.path.hasSuffix("/secrets") {
                if secretsForbidden { return .forbidden(resource: "secrets", namespace: "a") }
                return list([["metadata": ["name": "db", "namespace": "a"], "type": "Opaque", "data": ["password": .string(value)]],
                             ["metadata": ["name": "sa-token-x", "namespace": "a"], "type": "kubernetes.io/service-account-token"]])
            }
            if request.path.hasSuffix("/configmaps") {
                return request.query["continue"] == nil
                    ? list([named("one"), named("kube-root-ca.crt")], continueToken: "next")
                    : list([named("two")])
            }
            return list([])
        }
    }

    @Test func followsContinueAndSkipsWhatTheClusterWrites() async throws {
        let (client, host) = FakeAPI.client(handler: handler())
        let side = try await SpyglassLoader(client: client, cluster: "c").namespace("a")
        #expect(side.objects[.configMap]?.keys.sorted() == ["one", "two"])
        #expect(side.objects[.secret]?.keys.sorted() == ["db"])
        #expect(side.failures.isEmpty && side.truncated.isEmpty)
        let maps = FakeAPI.requests(host: host).filter { $0.path.hasSuffix("/configmaps") && $0.query["labelSelector"] == nil }
        #expect(maps.count == 2 && maps[0].query["limit"] == "500" && maps[1].query["continue"] == "next")
        let secrets = try #require(FakeAPI.requests(host: host).first { $0.path.hasSuffix("/secrets") && $0.query["fieldSelector"] != nil })
        #expect(secrets.query["fieldSelector"] == "type!=helm.sh/release.v1")
        let shown = side.objects.values.flatMap(\.values).map { SpyglassDocument.yaml($0, nil, options: SpyglassOptions()).left }.joined()
        #expect(!shown.contains(Fixture.first) && !shown.contains(Fixture.b64(Fixture.first)))
        #expect(!String(describing: side).contains(Fixture.b64(Fixture.first)))
    }

    @Test func aForbiddenKindIsSaidAndNeverReadAsAbsent() async throws {
        let (full, _) = FakeAPI.client(handler: handler())
        let (limited, _) = FakeAPI.client(handler: handler(secretsForbidden: true))
        let left = try await SpyglassLoader(client: full, cluster: "c").namespace("a")
        let right = try await SpyglassLoader(client: limited, cluster: "d").namespace("a")
        #expect(right.failures == [.secret: "Not permitted"])
        #expect(right.failure == nil)
        let rows = await SpyglassRow.rows(left: left, right: right, options: SpyglassOptions())
        #expect(rows.first { $0.kind == .secret }?.status == .notCompared)
        #expect(rows.filter { $0.kind == .configMap }.allSatisfy { $0.status == .same })
    }

    @Test func oneUnreadableSideKeepsTheOther() async throws {
        let (good, _) = FakeAPI.client(handler: handler())
        let (bad, _) = FakeAPI.client { _ in .json(["kind": "Status", "code": 500, "message": "boom"], status: 500) }
        let left = try await SpyglassLoader(client: good, cluster: "c").namespace("a")
        let right = try await SpyglassLoader(client: bad, cluster: "d").namespace("a")
        #expect(right.failure == "boom" && left.failure == nil)
        let rows = await SpyglassRow.rows(left: left, right: right, options: SpyglassOptions())
        #expect(!rows.isEmpty && rows.allSatisfy { $0.status == .notCompared })
    }

    @Test func theCapCutsAndSaysSo() async throws {
        let (client, _) = FakeAPI.client(handler: handler())
        var loader = SpyglassLoader(client: client, cluster: "c")
        loader.objectCap = 2
        let side = try await loader.namespace("a")
        #expect(side.truncated.contains(.configMap))
        var other = SpyglassSide()
        other.objects[.configMap] = ["zz": SpyglassDocument(object: ["kind": "ConfigMap", "metadata": ["name": "zz"]])]
        let rows = await SpyglassRow.rows(left: side, right: other, options: SpyglassOptions())
        #expect(rows.first { $0.name == "zz" }?.status == .notCompared)
    }

    @Test func cancellationStops() async throws {
        let (client, _) = FakeAPI.client(handler: handler())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SpyglassLoader(client: client, cluster: "c").namespace("a")
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func releasesAreDecodedAndCompared() async throws {
        let record = #"{"name":"web","namespace":"a","version":1,"info":{"status":"deployed"},"chart":{"metadata":{"name":"nginx","version":"1.0.0"}},"config":{"replicas":2},"manifest":""}"#
        let payload = Fixture.b64(TestGzip.helmPayload(record))
        let (client, _) = FakeAPI.client { [self] request in
            if request.accept?.contains("PartialObjectMetadataList") == true {
                return .json(helmMetadataPage(request.path.hasSuffix("/secrets") ? [(name: "web", namespace: "a", revision: 1, status: "deployed")] : []))
            }
            if request.path.hasSuffix("/sh.helm.release.v1.web.v1") {
                return .json(["apiVersion": "v1", "kind": "Secret", "type": "helm.sh/release.v1", "metadata": ["name": "sh.helm.release.v1.web.v1"],
                              "data": ["release": .string(payload)]])
            }
            return list([])
        }
        let side = try await SpyglassLoader(client: client, cluster: "c", cache: DecodedReleaseCache()).namespace("a")
        let document = try #require(side.objects[.helmRelease]?["web"])
        #expect(SpyglassDocument.summary(document, document, options: SpyglassOptions()) == "nginx-1.0.0")
    }

    @Test func aForbiddenReleaseListIsSaid() async throws {
        let (client, _) = FakeAPI.client { [self] request in
            if request.accept?.contains("PartialObjectMetadataList") == true { return .forbidden(resource: "secrets", namespace: "a") }
            return list([])
        }
        let side = try await SpyglassLoader(client: client, cluster: "c").namespace("a")
        #expect(side.failures == [.helmRelease: "Not permitted"])
    }

    @Test func anUnreadableReleaseIsNotCalledMissing() async throws {
        let (client, _) = FakeAPI.client { [self] request in
            if request.accept?.contains("PartialObjectMetadataList") == true {
                return .json(helmMetadataPage(request.path.hasSuffix("/secrets") ? [(name: "web", namespace: "a", revision: 1, status: "deployed")] : []))
            }
            if request.path.hasSuffix("/sh.helm.release.v1.web.v1") {
                return .json(["apiVersion": "v1", "kind": "Secret", "data": ["release": .string(Fixture.b64("not a release"))]])
            }
            return list([])
        }
        let broken = try await SpyglassLoader(client: client, cluster: "c", cache: DecodedReleaseCache()).namespace("a")
        #expect(broken.unreadableReleases.keys.sorted() == ["web"])
        var other = SpyglassSide()
        other.objects[.helmRelease] = ["web": SpyglassDocument(release: "web", chart: "c", version: "1.0.0", appVersion: nil, values: [:])]
        let rows = await SpyglassRow.rows(left: other, right: broken, options: SpyglassOptions())
        #expect(rows.map(\.status) == [.notCompared])
        #expect(rows.first?.note?.hasPrefix("The other side could not be read: ") == true)
        let alone = await SpyglassRow.rows(left: SpyglassSide(), right: broken, options: SpyglassOptions())
        #expect(alone.first?.note?.hasPrefix("Neither side could be read") == true)
    }

    @Test func aMistypedNamespaceIsSaidNotListedAsEmpty() async throws {
        let (client, _) = FakeAPI.client { [self] request in
            if request.path == "/api/v1/namespaces/typo" { return .notFound() }
            if request.accept?.contains("PartialObjectMetadataList") == true { return .json(helmMetadataPage([])) }
            return request.path.hasSuffix("/deployments/x") ? .notFound() : list([])
        }
        let loader = SpyglassLoader(client: client, cluster: "c")
        let side = try await loader.namespace("typo")
        #expect(side.failure == "There is no namespace named typo")
        await #expect(throws: KubeError.unsupported("There is no namespace named typo")) {
            _ = try await loader.object(.deployment, name: "x", namespace: "typo")
        }
        var other = SpyglassSide()
        other.objects[.configMap] = ["a": SpyglassDocument(object: ["kind": "ConfigMap", "metadata": ["name": "a"]])]
        #expect(await SpyglassRow.rows(left: other, right: side, options: SpyglassOptions()).map(\.status) == [.notCompared])
    }

    @Test func anUncheckableEmptyNamespaceClaimsNothing() async throws {
        let (client, _) = FakeAPI.client { [self] request in
            if request.path == "/api/v1/namespaces/a" { return .forbidden(resource: "namespaces", namespace: nil) }
            if request.accept?.contains("PartialObjectMetadataList") == true { return .json(helmMetadataPage([])) }
            return list([])
        }
        let side = try await SpyglassLoader(client: client, cluster: "c").namespace("a")
        #expect(side.namespaceUnverified)
        var other = SpyglassSide()
        other.objects[.configMap] = ["a": SpyglassDocument(object: ["kind": "ConfigMap", "metadata": ["name": "a"]])]
        #expect(await SpyglassRow.rows(left: other, right: side, options: SpyglassOptions()).map(\.status) == [.notCompared])
    }

    @Test func theByteBudgetCutsAndSaysSo() async throws {
        let (client, _) = FakeAPI.client(handler: handler())
        var loader = SpyglassLoader(client: client, cluster: "c")
        loader.byteBudget = 1
        let side = try await loader.namespace("a")
        #expect(side.truncated.contains(.configMap) && side.truncated.contains(.secret))
        #expect(side.objects[.configMap]?.isEmpty == true)
    }

    @Test func aStrayCancellationIsNotAnEmptySide() async {
        let client = RecordingClient()
        client.listError = KubeError.cancelled
        let side = await SpyglassLoader(client: client, cluster: "c").side("a")
        #expect(side.failure == "The read was interrupted")
    }

    @Test func namespaceNamesComeOnePage() async throws {
        let (client, host) = FakeAPI.client { [self] _ in list([named("b"), named("a")], continueToken: "more") }
        let page = try await SpyglassLoader(client: client, cluster: "c").namespaceNames()
        #expect(page.names == ["a", "b"] && page.more)
        #expect(FakeAPI.requests(host: host).map { $0.query["limit"] } == ["500"])
    }

    @Test func aMissingObjectIsNil() async throws {
        let (client, _) = FakeAPI.client { request in request.path == "/api/v1/namespaces/a" ? .json([:]) : .notFound() }
        #expect(try await SpyglassLoader(client: client, cluster: "c").object(.deployment, name: "x", namespace: "a") == nil)
    }
}
