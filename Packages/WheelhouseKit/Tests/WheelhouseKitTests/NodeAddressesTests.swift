import Foundation
import Testing
@testable import WheelhouseKit

@Suite("Node addresses")
struct NodeAddressesTests {
    @Test func ipsComeFirstWithReadableLabels() {
        let raw: [JSONValue] = [
            ["type": "Hostname", "address": "worker-1"],
            ["type": "ExternalIP", "address": "203.0.113.7"],
            ["type": "InternalIP", "address": "10.0.0.2"],
            ["type": "InternalIP", "address": "fd00::2"],
            ["type": "InternalDNS", "address": "worker-1.internal"],
            ["type": "InternalIP", "address": ""],
        ]
        let rows = NodeAddresses.rows(raw)
        #expect(rows.map(\.label) == ["Internal IP", "Internal IP", "External IP", "Internal DNS", "Hostname"])
        #expect(rows.map(\.value) == ["10.0.0.2", "fd00::2", "203.0.113.7", "worker-1.internal", "worker-1"])
        #expect(rows.map(\.isIP) == [true, true, true, false, false])
    }

    @Test func noAddressesGiveNoRows() {
        #expect(NodeAddresses.rows([]).isEmpty)
    }
}
