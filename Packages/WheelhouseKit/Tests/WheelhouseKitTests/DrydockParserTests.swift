import Foundation
import Synchronization
import Testing
@testable import WheelhouseKit

private func utc(_ text: String) -> Date { (try? Date(text, strategy: .iso8601)) ?? .distantPast }

/// Made with `openssl req -x509`; the private key was discarded. It checks the DER reader against a real encoder.
private let opensslCertificate = """
-----BEGIN CERTIFICATE-----
MIIDHjCCAgagAwIBAgIJAIZhO7AfQ3o5MA0GCSqGSIb3DQEBCwUAMDExFDASBgNV
BAoMC0V4YW1wbGUgT3JnMRkwFwYDVQQDDBByZWFsLmV4YW1wbGUuY29tMB4XDTI2
MTIyMzE3Mzg0NVoXDTI4MDEyNzE3Mzg0NVowMTEUMBIGA1UECgwLRXhhbXBsZSBP
cmcxGTAXBgNVBAMMEHJlYWwuZXhhbXBsZS5jb20wggEiMA0GCSqGSIb3DQEBAQUA
A4IBDwAwggEKAoIBAQDYJ5TkVp3anIa06KCOnQt34jGnLhJrMtX1LS47xbqFA+yR
4FVYryUWMVA364uuivgTvAhw3nfwcwJjInoJ7bhTwRkYDrDjVUXUwMRSpz8zM2uB
WsruJu1RNbdzSaPkor78cbwEdR18akEYIf7+J6DRjKT5zSPNgDU7anPW5GndR9+2
8zRT5oHkJHUP97ehQ/h8fxbuAeGXuu86Yhxq6ayAbekfUcFUF1AoG4XQv8yJNkTg
HxQH34BJXU3elq6iSH7ELPoBplLRdxjmctXAWq5JvctrSh9coDcyhlNHMl8g2FiX
lmW9jXYgjzIvlkNCS5dkuXNoads1DXT2Ixgzb6exAgMBAAGjOTA3MDUGA1UdEQQu
MCyCEHJlYWwuZXhhbXBsZS5jb22CEiouYXBwcy5leGFtcGxlLmNvbYcECgAABzAN
BgkqhkiG9w0BAQsFAAOCAQEAvEpjDwSqAldOQ6VrTeJP7w5x7WAG3kMpQSHl+H0l
UIyOia6z+K+06MOoJ6XXMlaG/hMsPpvxihxTEzJy6ciHrubfF/LRZ2soZWbDx4CY
hj6SyMyppxhr9+1skK/oZ5kiSweTkYYs1KPfl9WHKZ8l4IJ6z+v0OX+lO4Q2mt73
BI+S5Pkge6W63tRaxDDo2WMsV8kHUjS5zK6Hq07Pfr5sniS1791wKm5/mVLte5ed
txn2Sgt6yLYtEyCawMPqCnIErxEvIIOBtxB/QLub6oht93gWteO1LTw6Q7T0r+Gl
h6eFq0ta/YCf/GjzqwaLx7ELiQcBNv4WhyKF+wc/95c1Yw==
-----END CERTIFICATE-----
"""

struct DrydockParserTests {
    @Test func minorVersionsReadVendorForms() {
        #expect(MinorVersion("v1.33.4-gke.100") == MinorVersion(1, 33))
        #expect(MinorVersion("v1.31.4+k3s1") == MinorVersion(1, 31))
        #expect(MinorVersion("1.34") == MinorVersion(1, 34))
        #expect(MinorVersion(kubeVersion: KubeVersion(major: "1", minor: "33+", gitVersion: "")) == MinorVersion(1, 33))
        #expect(MinorVersion(kubeVersion: KubeVersion(major: "", minor: "", gitVersion: "v1.29.1-eks-abc")) == MinorVersion(1, 29))
        for bad in ["", "v", "1", "1.", ".3", "one.two", "99999999999999999999.1", "1.-3", "\u{0661}.3"] { #expect(MinorVersion(bad) == nil, "\(bad)") }
        #expect(MinorVersion(1, 9) < MinorVersion(1, 16))
    }

    @Test(arguments: [
        ("extensions/v1beta1", "Deployment", 16, "apps/v1"), ("apps/v1beta2", "DaemonSet", 16, "apps/v1"),
        ("extensions/v1beta1", "Ingress", 22, "networking.k8s.io/v1"), ("apiextensions.k8s.io/v1beta1", "CustomResourceDefinition", 22, "apiextensions.k8s.io/v1"),
        ("rbac.authorization.k8s.io/v1beta1", "RoleBinding", 22, "rbac.authorization.k8s.io/v1"), ("storage.k8s.io/v1beta1", "CSINode", 22, "storage.k8s.io/v1"),
        ("batch/v1beta1", "CronJob", 25, "batch/v1"), ("policy/v1beta1", "PodDisruptionBudget", 25, "policy/v1"),
        ("autoscaling/v2beta1", "HorizontalPodAutoscaler", 25, "autoscaling/v2"), ("autoscaling/v2beta2", "HorizontalPodAutoscaler", 26, "autoscaling/v2"),
        ("storage.k8s.io/v1beta1", "CSIStorageCapacity", 27, "storage.k8s.io/v1"),
        ("flowcontrol.apiserver.k8s.io/v1beta2", "FlowSchema", 29, "flowcontrol.apiserver.k8s.io/v1"),
        ("flowcontrol.apiserver.k8s.io/v1beta3", "PriorityLevelConfiguration", 32, "flowcontrol.apiserver.k8s.io/v1"),
        ("authentication.k8s.io/v1beta1", "SelfSubjectReview", 33, "authentication.k8s.io/v1"),
        ("networking.k8s.io/v1beta1", "ServiceCIDR", 37, "networking.k8s.io/v1"), ("resource.k8s.io/v1beta1", "ResourceClaim", 38, "resource.k8s.io/v1"),
        ("admissionregistration.k8s.io/v1beta1", "MutatingAdmissionPolicy", 40, "admissionregistration.k8s.io/v1"),
    ])
    func tableRows(_ row: (String, String, Int, String)) {
        let entry = KubeDeprecations.entry(apiVersion: row.0, kind: row.1)
        #expect(entry?.removedIn == MinorVersion(1, row.2) && entry?.replacement == row.3)
        #expect(entry.map { ($0.deprecatedIn ?? $0.removedIn) <= $0.removedIn } == true)
    }

    @Test func tableIsConsistent() {
        let keys = KubeDeprecations.table.map { "\($0.apiVersion)|\($0.kind)" }
        #expect(Set(keys).count == keys.count)
        // Later releases are announced only; alpha versions are left out of the generated rows.
        #expect(KubeDeprecations.table.map(\.removedIn).max()! > KubeDeprecations.knownThrough)
        #expect(KubeDeprecations.lifecycleTag == "v\(KubeDeprecations.knownThrough).0")
        #expect(KubeDeprecations.lifecycleRows.allSatisfy { !$0.apiVersion.contains("alpha") && $0.removedIn > MinorVersion(1, 32) })
        #expect(KubeDeprecations.entry(apiVersion: "policy/v1beta1", kind: "PodSecurityPolicy")?.replacement == nil)
        #expect(KubeDeprecations.entry(apiVersion: "apps/v1", kind: "Deployment") == nil)
    }

    @Test func metricSamplesSurviveHostileLines() {
        let text = """
        apiserver_requested_deprecated_apis{group="policy",removed_release="1.25",resource="podsecuritypolicies",subresource="",version="v1beta1"} 1
        apiserver_requested_deprecated_apis{group="",removed_release="",resource="componentstatuses",subresource="",version="v1"} 1 1700000000
        apiserver_requested_deprecated_apis{group="x",resource="things",version="v1"} 0
        apiserver_requested_deprecated_apis{group="x",resource="things",version="v1"
        apiserver_requested_deprecated_apis{group="x\\",resource="things",version="v1"} 1
        apiserver_requested_deprecated_apis{group="a\nb",resource="things",version="v1"} 1
        apiserver_requested_deprecated_apis{resource="things",version="v1"} NaN
        apiserver_requested_deprecated_apis{=",",} 1
        apiserver_requested_deprecated_apis_total{version="v1",resource="x"} 1
        """
        let parsed = DeprecatedAPIRequest.parse(Data(text.utf8))
        #expect(Set(parsed.requests.map(\.resource)) == ["podsecuritypolicies", "componentstatuses"])
        #expect(parsed.requests.first { $0.resource == "podsecuritypolicies" }?.removedRelease == MinorVersion(1, 25))
        #expect(parsed.requests.first { $0.resource == "componentstatuses" }?.apiVersion == "v1")
        #expect(!parsed.truncated)
    }

    private func filter(_ text: String, truncate: Bool = false) throws -> Data {
        var f = DeprecationMetricFilter()
        for byte in text.utf8 { f.consume(byte) }
        if truncate { f.markTruncated() }
        return try f.finish()
    }

    @Test func onlyTheWantedSamplesAreKept() throws {
        let sample = "apiserver_requested_deprecated_apis{group=\"a\",resource=\"b\",version=\"v1\"} 1"
        let long = "apiserver_requested_deprecated_apis{" + String(repeating: "x", count: 10_000)
        let kept = try filter("# HELP other\nother_metric{secret=\"x\"} 1\n\(sample)\n\(long)\n")
        #expect(!String(decoding: kept, as: UTF8.self).contains("other_metric"))
        let parsed = DeprecatedAPIRequest.parse(kept)
        #expect(parsed.requests.count == 1 && parsed.truncated)
        #expect(DeprecatedAPIRequest.parse(try filter("# TYPE x gauge\n")).requests.isEmpty)
        #expect(DeprecatedAPIRequest.parse(try filter("# TYPE x gauge\napiserver_req", truncate: true)).truncated)
        #expect(throws: KubeError.self) { try filter("<html>sign in</html>\n") }
        #expect(throws: KubeError.self) { try filter("") }
    }

    @Test func volumeStatisticsIgnoreNonsense() throws {
        let json = """
        {"pods":[{"volume":[
          {"pvcRef":{"name":"a","namespace":"n"},"usedBytes":50,"capacityBytes":100,"inodes":10,"inodesUsed":9},
          {"pvcRef":{"name":"neg","namespace":"n"},"usedBytes":-1,"capacityBytes":100},
          {"pvcRef":{"name":"zero","namespace":"n"},"usedBytes":1,"capacityBytes":0},
          {"pvcRef":{"name":"text","namespace":"n"},"usedBytes":"1","capacityBytes":100},
          {"pvcRef":{"name":"huge","namespace":"n"},"usedBytes":1e300,"capacityBytes":1e300},
          {"name":"tmp","usedBytes":1,"capacityBytes":2}, "junk", null]}, {}, {"volume":7}]}
        """
        let samples = try VolumeSample.parse(Data(json.utf8))
        #expect(samples.map(\.claim) == ["a", "huge"])
        for bad in ["", "[]", "{}", "{\"pods\":3}", "not json", String(repeating: "[", count: 2000)] {
            #expect(throws: KubeError.self) { try VolumeSample.parse(Data(bad.utf8)) }
        }
    }

    @Test func volumeLevelsAndSharedDisk() {
        #expect(VolumeLevel.of(fraction: 0.79) == .normal && VolumeLevel.of(fraction: 0.8) == .warning && VolumeLevel.of(fraction: 0.9) == .critical)
        var e = VolumeEntry(namespace: "n", claim: "c", requestedBytes: 100, pods: [],
                            sample: VolumeSample(namespace: "n", claim: "c", usedBytes: 10, capacityBytes: 150, inodes: 100, inodesUsed: 80, time: nil))
        #expect(!e.isSharedDisk && e.inodePercent == nil)
        e.sample?.capacityBytes = 151
        e.sample?.inodesUsed = 81
        #expect(e.isSharedDisk && e.inodePercent == 81)
    }

    @Test func certificatesFromOpenSSL() throws {
        let info = try #require(try CertificateParser.certificates(pem: opensslCertificate).first)
        #expect(info.subject == "real.example.com" && info.issuer == "real.example.com" && info.selfSigned)
        #expect(info.dnsNames == ["real.example.com", "*.apps.example.com", "10.0.0.7"])
        #expect(info.notBefore == utc("2026-12-23T17:38:45Z") && info.notAfter == utc("2028-01-27T17:38:45Z"))
        #expect(info.serial == "86:61:3B:B0:1F:43:7A:39")
    }

    @Test func builtCertificatesRoundTrip() throws {
        let pem = DemoCertificate.pem(subject: "leaf", issuer: "ca", dnsNames: ["a.example.com"], notBefore: utc("2026-01-01T00:00:00Z"),
                                      notAfter: utc("2027-01-01T00:00:00Z"))
        let info = try #require(try CertificateParser.certificates(pem: pem).first)
        #expect(info.subject == "leaf" && info.issuer == "ca" && !info.selfSigned && info.dnsNames == ["a.example.com"])
    }

    @Test func hostilePEMIsAnErrorNeverACrash() {
        let begin = "-----BEGIN CERTIFICATE-----\n", end = "\n-----END CERTIFICATE-----\n"
        let key = PEM.encode(label: "PRIVATE KEY", der: Data([1, 2, 3]))
        for bad in ["", "garbage", key, begin + "!!!!" + end, begin + "AAAA" + end, begin + "MIIB" + end, "-----BEGIN -----\n-----END -----",
                    begin + String(repeating: "A", count: 600_000) + end] {
            #expect(throws: CertificateParseError.self) { try CertificateParser.certificates(pem: bad) }
        }
        // Every truncation of a real certificate, and single bytes changed, must end in a value or an error.
        let der = [UInt8](PEM.decode(opensslCertificate)[0].der)
        for length in stride(from: 0, to: der.count, by: 7) { _ = try? CertificateParser.certificate(der: Data(der.prefix(length))) }
        for index in stride(from: 0, to: der.count, by: 3) {
            var changed = der
            changed[index] = changed[index] &+ 0x7F
            _ = try? CertificateParser.certificate(der: Data(changed))
        }
    }

    @Test func wildcardsCoverOneLabel() {
        #expect(CertificateHosts.covers(["*.example.com"], host: "A.example.com"))
        #expect(CertificateHosts.covers(["*.example.com"], host: "*.example.com"))
        #expect(CertificateHosts.covers(["shop.example.com"], host: "shop.example.com"))
        for host in ["example.com", "a.b.example.com", ".example.com", "aexample.com"] { #expect(!CertificateHosts.covers(["*.example.com"], host: host), "\(host)") }
        #expect(!CertificateHosts.covers([], host: "a.example.com"))
        #expect(!CertificateHosts.covers(["a.*.com"], host: "a.b.com"))
    }

    @Test func certificateStatusBoundaries() {
        let drydockNow = utc("2027-01-01T00:00:00Z")
        func status(_ days: Double) -> CertificateStatus { .of(notAfter: drydockNow.addingTimeInterval(days * 86400), now: drydockNow) }
        #expect(status(0) == .expired && status(7) == .critical && status(7.01) == .warning && status(30) == .warning && status(30.01) == .good)
    }
}
