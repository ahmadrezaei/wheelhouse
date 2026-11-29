import Foundation
import Testing
@testable import WheelhouseKit

/// A node that is rebooting (the kubelet stopped posting status) must stay in node lists with a NotReady status.
@Suite("NotReady node decoding")
struct NotReadyNodeDecodingTests {
    static let json = #"""
    {"apiVersion":"v1","kind":"NodeList","metadata":{"resourceVersion":"123"},"items":[
     {"metadata":{"name":"worker-1","uid":"u1","resourceVersion":"100","creationTimestamp":"2026-01-01T00:00:00Z",
       "labels":{"kubernetes.io/hostname":"worker-1"},"annotations":{"node.alpha.kubernetes.io/ttl":"0"}},
      "spec":{"podCIDR":"10.244.1.0/24","podCIDRs":["10.244.1.0/24"],"providerID":"hcloud://1",
       "taints":[{"key":"node.kubernetes.io/unreachable","effect":"NoSchedule","timeAdded":"2026-11-29T10:00:00Z"},
                 {"key":"node.kubernetes.io/unreachable","effect":"NoExecute","timeAdded":"2026-11-29T10:00:05Z"}]},
      "status":{"capacity":{"cpu":"4","memory":"8000000Ki","pods":"110"},"allocatable":{"cpu":"4","memory":"7800000Ki","pods":"110"},
       "conditions":[
        {"type":"MemoryPressure","status":"Unknown","lastHeartbeatTime":"2026-11-29T09:59:00Z","lastTransitionTime":"2026-11-29T10:00:00Z","reason":"NodeStatusUnknown","message":"Kubelet stopped posting node status."},
        {"type":"Ready","status":"Unknown","lastHeartbeatTime":"2026-11-29T09:59:00Z","lastTransitionTime":"2026-11-29T10:00:00Z","reason":"NodeStatusUnknown","message":"Kubelet stopped posting node status."}],
       "addresses":[{"type":"InternalIP","address":"10.0.0.2"},{"type":"Hostname","address":"worker-1"}],
       "daemonEndpoints":{"kubeletEndpoint":{"Port":10250}},
       "nodeInfo":{"machineID":"m","systemUUID":"s","bootID":"b","kernelVersion":"6.1","osImage":"Ubuntu","containerRuntimeVersion":"containerd://1.7","kubeletVersion":"v1.31.0","kubeProxyVersion":"v1.31.0","operatingSystem":"linux","architecture":"amd64"},
       "images":[{"names":["registry.k8s.io/pause:3.9"],"sizeBytes":1}]}}]}
    """#

    @Test func aRebootingNodeDecodesTypedAndUntyped() throws {
        let typed = try KubeJSON.decoder.decode(KubeList<Node>.self, from: Data(Self.json.utf8))
        #expect(typed.skippedItems == 0)
        #expect(typed.items.first?.isReady == false)
        let raw = try KubeJSON.decoder.decode(KubeList<Unstructured>.self, from: Data(Self.json.utf8))
        #expect(raw.skippedItems == 0)
        #expect(raw.items.count == 1)
    }
}
