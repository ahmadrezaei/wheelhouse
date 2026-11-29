import Foundation

/// The addresses of a node (`status.addresses`), with readable labels, IPs first: Internal IP, External IP, then DNS names and the
/// hostname. Several entries of one type (dual-stack IPv4 and IPv6) keep the order the kubelet reported.
public enum NodeAddresses {
    public struct Row: Hashable, Sendable {
        public let label: String
        public let value: String
        public let isIP: Bool
    }

    private static let order = ["InternalIP", "ExternalIP", "InternalDNS", "ExternalDNS", "Hostname"]

    public static func rows(_ addresses: [JSONValue]) -> [Row] {
        let pairs: [(type: String, address: String, index: Int)] = addresses.enumerated().compactMap { i, a in
            guard let address = a["address"]?.stringValue, !address.isEmpty else { return nil }
            return (a["type"]?.stringValue ?? "", address, i)
        }
        let sorted = pairs.sorted { l, r in
            let lo = order.firstIndex(of: l.type) ?? order.count, ro = order.firstIndex(of: r.type) ?? order.count
            return lo != ro ? lo < ro : l.index < r.index
        }
        return sorted.map { Row(label: label(for: $0.type), value: $0.address, isIP: $0.type.hasSuffix("IP")) }
    }

    static func label(for type: String) -> String {
        switch type {
        case "InternalIP": "Internal IP"
        case "ExternalIP": "External IP"
        case "InternalDNS": "Internal DNS"
        case "ExternalDNS": "External DNS"
        case "Hostname": "Hostname"
        case "": "Address"
        default: type
        }
    }
}
