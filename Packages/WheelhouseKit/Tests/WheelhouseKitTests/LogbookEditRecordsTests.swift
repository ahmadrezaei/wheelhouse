import Testing
import Foundation
@testable import WheelhouseKit

/// The live metadata-only list behind "last edited by".
@Suite("Logbook edit records, live client")
struct LogbookEditRecordsTests {
    private func page(_ name: String, next: String?) -> JSONValue {
        var metadata: [String: JSONValue] = [:]
        if let next { metadata["continue"] = .string(next) }
        return ["kind": "PartialObjectMetadataList", "metadata": .object(metadata), "items": [["metadata": [
            "name": .string(name), "namespace": "apps",
            "managedFields": [["manager": "kubectl", "time": "2026-11-01T10:00:00Z", "fieldsV1": ["f:data": [:]]]]]]]]
    }

    @Test func asksForMetadataOnlyAndFollowsTheContinueToken() async throws {
        let first = page("a", next: "t1"), second = page("b", next: nil)
        let (client, host) = FakeAPI.client { request in .json(request.query["continue"] == nil ? first : second) }
        let one = try await client.listEditRecords(kind: .secret, namespace: "apps", continueToken: nil, limit: 500)
        let two = try await client.listEditRecords(kind: .secret, namespace: "apps", continueToken: one.continueToken, limit: 500)
        #expect(one.continueToken == "t1" && two.continueToken == nil)
        #expect((one.items + two.items).map(\.name) == ["a", "b"])
        #expect(one.items.first?.edits.first?.manager == "kubectl")
        let requests = FakeAPI.requests(host: host)
        #expect(requests.map(\.accept) == Array(repeating: "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1", count: 2))
        #expect(requests.map { $0.query["limit"] } == ["500", "500"])
        #expect(requests.map { $0.query["continue"] } == [nil, "t1"])
        #expect(requests.allSatisfy { $0.method == "GET" && $0.path == "/api/v1/namespaces/apps/secrets" })
    }
}
