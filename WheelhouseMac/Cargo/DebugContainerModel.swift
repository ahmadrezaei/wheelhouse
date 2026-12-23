import Foundation
import Observation
import WheelhouseKit
import WheelhouseUI

/// One "Debug Container…" sheet: the form, the confirmation, and the wait until the new container runs.
@MainActor @Observable
final class DebugContainerModel {
    enum Phase: Equatable {
        case loading
        case unavailable(String)
        case form
        /// The patch was accepted; `detail` is the kubelet's latest word (an image pull error, say).
        case waiting(detail: String?)
        case failed(String)
        case running(String)
    }

    let pod: ResourceRef
    private(set) var phase: Phase = .loading
    private(set) var containers: [String] = []
    var image = DebugContainer.defaultImage
    var target: String?
    var profile = DebugProfile.standard
    var limit = DebugTimeLimit.oneHour
    var confirm: ConfirmRequest?
    private(set) var recentImages: [String] = []

    @ObservationIgnored private var names: Set<String> = []
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    /// App Lock: nothing is confirmed or sent while it is on.
    @ObservationIgnored var isLocked: @MainActor () -> Bool = { false }

    init(pod: ResourceRef, defaults: UserDefaults = .standard) {
        self.pod = pod
        self.defaults = defaults
        recentImages = DebugImageHistory.recent(defaults)
    }

    var spec: DebugContainerSpec {
        DebugContainerSpec(image: image.trimmingCharacters(in: .whitespaces), target: target, profile: profile, limit: limit)
    }
    var imageProblem: String? { DebugContainer.imageProblem(spec.image) }

    func load(config: ClusterConfig?, client: (any KubeClientProtocol)?) async {
        guard let config, let client, let namespace = pod.namespace else { phase = .unavailable("This cluster was removed."); return }
        if config.isDemo { phase = .unavailable("Debug containers are not available in Demo mode."); return }
        if config.readOnly { phase = .unavailable(MutationPolicy.readOnlyReason); return }
        do {
            let raw = try await client.getRaw(.pod, name: pod.name, namespace: namespace)
            if let why = DebugContainer.ineligibility(of: raw) { phase = .unavailable(why); return }
            names = DebugContainer.containerNames(of: raw)
            containers = raw.value(at: "spec.containers")?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
            let preferred = raw["metadata"]?["annotations"]?["kubectl.kubernetes.io/default-container"]?.stringValue
            target = preferred.flatMap { containers.contains($0) ? $0 : nil } ?? containers.first
            phase = .form
        } catch {
            phase = .unavailable((error as? KubeError)?.summary ?? error.localizedDescription)
        }
    }

    /// The confirmation: server dry-run first, typed on Production, refused on a read-only cluster.
    func requestConfirmation(config: ClusterConfig, client: any KubeClientProtocol) {
        guard !isLocked(), imageProblem == nil, let namespace = pod.namespace else { return }
        let spec = spec, name = DebugContainer.newName(existing: names), podName = pod.name
        let patch = DebugContainer.patch(spec, name: name)
        confirm = ConfirmRequest(
            title: "Add a debug container to \(podName)?",
            message: DebugContainer.permanenceNote,
            verb: "Add Debug Container", cluster: config, namespace: namespace, resource: "pod/\(podName)", confirmationText: podName,
            facts: [.init("Image", spec.image), .init("Target container", spec.target ?? "None"), .init("Access profile", spec.profile.title),
                    .init("Stops after", spec.limit.title), .init("Container name", name)],
            dryRun: {
                if let failure = await DebugContainer.dryRun(client: client, pod: podName, namespace: namespace, patch: patch, profile: spec.profile) {
                    return .failed(failure)
                }
                return .passed("Server accepted the debug container")
            },
            action: { [weak self] in
                guard let self, !isLocked() else { throw KubeError.cancelled }
                _ = try await client.patch(.pod, name: podName, namespace: namespace, subresource: "ephemeralcontainers", patch: patch, options: MutationOptions())
                accepted(name, image: spec.image, client: client)
            })
    }

    func accepted(_ container: String, image: String, client: any KubeClientProtocol) {
        DebugImageHistory.remember(image, defaults)
        guard let namespace = pod.namespace else { return }
        phase = .waiting(detail: nil)
        let podName = pod.name
        waitTask = Task { [weak self] in
            do {
                let outcome = try await DebugContainer.waitUntilRunning(
                    container: container,
                    fetch: { try await client.getRaw(.pod, name: podName, namespace: namespace) },
                    update: { [weak self] detail in await self?.note(detail) })
                guard !Task.isCancelled else { return }
                switch outcome {
                case .running: self?.phase = .running(container)
                case .failed(let why): self?.phase = .failed(why)
                case .timedOut(let detail):
                    self?.phase = .failed("The debug container did not start within 90 seconds.\(detail.map { " \($0)" } ?? "")")
                }
            } catch is CancellationError {
            } catch {
                self?.phase = .failed((error as? KubeError)?.summary ?? error.localizedDescription)
            }
        }
    }

    private func note(_ detail: String?) {
        if case .waiting = phase { phase = .waiting(detail: detail) }
    }

    func lockEngaged() {
        confirm = nil
        cancel()
    }

    func cancel() {
        waitTask?.cancel()
        waitTask = nil
    }
}
