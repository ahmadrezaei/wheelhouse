import Foundation

/// The security context of a debug container. There is deliberately no privileged profile.
public enum DebugProfile: String, CaseIterable, Hashable, Sendable {
    case standard, restricted

    public var title: String { self == .standard ? "Standard" : "Restricted" }
    public var explanation: String {
        switch self {
        case .standard: "No security settings of its own: the image's user and the runtime's defaults."
        case .restricted: "Runs as a non-root user with all capabilities dropped, for namespaces with the restricted Pod Security level."
        }
    }
}

public enum DebugTimeLimit: Int, CaseIterable, Hashable, Sendable {
    case quarterHour = 900
    case oneHour = 3600
    case fourHours = 14400

    public var title: String {
        switch self {
        case .quarterHour: "15 minutes"
        case .oneHour: "1 hour"
        case .fourHours: "4 hours"
        }
    }
}

public struct DebugContainerSpec: Hashable, Sendable {
    public var image: String
    /// The container whose process namespace to join; nil for none.
    public var target: String?
    public var profile: DebugProfile
    public var limit: DebugTimeLimit
    public init(image: String = DebugContainer.defaultImage, target: String? = nil, profile: DebugProfile = .standard, limit: DebugTimeLimit = .oneHour) {
        self.image = image
        self.target = target
        self.profile = profile
        self.limit = limit
    }
}

/// Ephemeral debug containers: the patch, who can have one, and what its status means.
public enum DebugContainer {
    public static let defaultImage = "busybox:1.37"
    public static let permanenceNote = "Kubernetes can't remove a debug container from a pod. It stops after the time limit and stays listed until the pod is deleted."
    public static let namePrefix = "wh-debug-"

    public static func newName(existing: Set<String> = []) -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        while true {
            let name = namePrefix + String((0..<5).map { _ in letters.randomElement() ?? "a" })
            if !existing.contains(name) { return name }
        }
    }

    /// nil when `image` reads as an image reference: `[registry[:port]/]repository[:tag][@sha256:…]`.
    public static func imageProblem(_ image: String) -> String? {
        if image.isEmpty { return "Enter an image." }
        let component = "[a-z0-9]+(?:(?:\\.|_|__|-+)[a-z0-9]+)*"
        let host = "(?:(?:localhost|[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+|\\[[0-9A-Fa-f:]+\\])(?::[0-9]{1,5})?|[A-Za-z0-9-]+:[0-9]{1,5})"
        let pattern = "^(?:\(host)/)?\(component)(?:/\(component))*(?::[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?(?:@sha256:[a-f0-9]{64})?$"
        // `\z`, not `$`: a trailing newline must not pass.
        guard image.utf8.count <= 512, image.range(of: String(pattern.dropLast()) + "\\z", options: .regularExpression) != nil else {
            return "This is not a valid image reference."
        }
        return nil
    }

    /// Why this pod cannot get a debug container, or nil.
    public static func ineligibility(of pod: JSONValue) -> String? {
        let owners = pod.value(at: "metadata.ownerReferences")?.arrayValue ?? []
        if pod["metadata"]?["annotations"]?["kubernetes.io/config.mirror"] != nil || owners.contains(where: { $0["kind"]?.stringValue == "Node" }) {
            return "This is a static pod that its node runs from a file, so Kubernetes can't add a container to it."
        }
        switch pod.value(at: "status.phase")?.stringValue {
        case "Succeeded", "Failed": return "This pod has finished, so a new container would never start."
        default: break
        }
        if pod.value(at: "metadata.deletionTimestamp") != nil { return "This pod is being deleted." }
        return nil
    }

    /// Every container name already in the pod.
    public static func containerNames(of pod: JSONValue) -> Set<String> {
        Set(["spec.containers", "spec.initContainers", "spec.ephemeralContainers"]
            .flatMap { pod.value(at: $0)?.arrayValue ?? [] }.compactMap { $0["name"]?.stringValue })
    }

    public static func command(limit: DebugTimeLimit) -> [String] {
        ["/bin/sh", "-c", "trap 'exit 0' TERM INT; sleep \(limit.rawValue) & wait $!"]
    }

    /// A strategic merge patch for `pods/<name>/ephemeralcontainers` that adds one container.
    public static func patch(_ spec: DebugContainerSpec, name: String) -> KubePatch {
        var container: [String: JSONValue] = [
            "name": .string(name),
            "image": .string(spec.image),
            "imagePullPolicy": "IfNotPresent",
            "command": .array(command(limit: spec.limit).map { .string($0) }),
        ]
        if let target = spec.target { container["targetContainerName"] = .string(target) }
        if spec.profile == .restricted {
            container["securityContext"] = [
                "runAsNonRoot": true,
                "runAsUser": 65532,
                "allowPrivilegeEscalation": false,
                "capabilities": ["drop": ["ALL"]],
                "seccompProfile": ["type": "RuntimeDefault"],
            ]
        }
        return .strategicMerge(["spec": ["ephemeralContainers": .array([.object(container)])]])
    }

    /// The hint to add when a dry-run was refused.
    public static func dryRunHint(_ message: String, profile: DebugProfile) -> String? {
        guard profile == .standard, message.contains("violates PodSecurity") || message.contains("PodSecurity \"restricted") else { return nil }
        return "This namespace enforces a Pod Security level. Try the Restricted access profile."
    }

    /// The server dry-run of the patch: nil when it passed, else what to show. A Pod Security refusal is a 403, whose summary drops
    /// the server's words, so the message itself is shown and read for the hint.
    public static func dryRun(client: any KubeClientProtocol, pod: String, namespace: String, patch: KubePatch, profile: DebugProfile) async -> String? {
        do {
            _ = try await client.patch(.pod, name: pod, namespace: namespace, subresource: "ephemeralcontainers", patch: patch,
                                       options: MutationOptions(dryRun: true))
            return nil
        } catch {
            let message = message(of: error)
            return [message, dryRunHint(message, profile: profile)].compactMap { $0 }.joined(separator: " ")
        }
    }

    public static func message(of error: Error) -> String {
        guard let kube = error as? KubeError else { return error.localizedDescription }
        if case .forbidden(_, _, _, let message) = kube, !message.isEmpty { return message }
        return kube.summary
    }

    // MARK: Status

    public enum State: Equatable, Sendable {
        case running
        /// Not there yet; `detail` is the kubelet's own reason and message (an image pull error, say).
        case waiting(detail: String?)
        /// It will not start.
        case failed(String)
    }

    public static func state(of pod: JSONValue, container: String) -> State {
        let statuses = pod.value(at: "status.ephemeralContainerStatuses")?.arrayValue ?? []
        guard let status = statuses.first(where: { $0["name"]?.stringValue == container }) else { return .waiting(detail: nil) }
        if status.value(at: "state.running") != nil { return .running }
        if let waiting = status.value(at: "state.waiting") {
            let reason = waiting["reason"]?.stringValue ?? "Waiting"
            let message = waiting["message"]?.stringValue ?? ""
            if let missing = noShell(message) { return .failed(missing) }
            let detail = message.isEmpty ? reason : "\(reason): \(message)"
            if reason == "InvalidImageName" || reason == "CreateContainerConfigError" || reason == "RunContainerError" { return .failed(detail) }
            return .waiting(detail: reason == "ContainerCreating" || reason == "PodInitializing" ? nil : detail)
        }
        if let ended = status.value(at: "state.terminated") {
            let message = ended["message"]?.stringValue ?? ""
            if let missing = noShell(message) { return .failed(missing) }
            let reason = ended["reason"]?.stringValue ?? "Exited"
            return .failed("The debug container stopped (\(reason)\(ended["exitCode"]?.intValue.map { ", exit \($0)" } ?? ""))\(message.isEmpty ? "." : ": \(message)")")
        }
        return .waiting(detail: nil)
    }

    private static func noShell(_ message: String) -> String? {
        guard message.contains("/bin/sh"), message.contains("no such file or directory") || PodTransfer.saysMissingExecutable(message) else { return nil }
        return "This image has no /bin/sh, so Wheelhouse can't use it for a debug container. Choose an image with a shell, such as \(defaultImage)."
    }

    public static let startTimeout: Duration = .seconds(90)

    public enum WaitOutcome: Equatable, Sendable {
        case running
        case failed(String)
        case timedOut(lastDetail: String?)
    }

    /// Polls the one pod once a second until the container runs, fails or `timeout` passes. Throws on cancellation and when the pod
    /// can no longer be read; a passing network error is retried.
    public static func waitUntilRunning(container: String, attempts: Int = 90, fetch: @Sendable () async throws -> JSONValue,
                                        pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
                                        deadline: ContinuousClock.Instant = .now + startTimeout,
                                        update: @Sendable (String?) async -> Void = { _ in }) async throws -> WaitOutcome {
        var last: String?
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if attempt > 0 { try await pause() }
            if ContinuousClock.now >= deadline { break }
            do {
                switch state(of: try await fetch(), container: container) {
                case .running: return .running
                case .failed(let why): return .failed(why)
                case .waiting(let detail):
                    if let detail { last = detail }
                    await update(last)
                }
            } catch let error as KubeError {
                switch error {
                case .notFound, .forbidden, .unauthorized: throw error
                default: last = error.summary
                }
            }
        }
        return .timedOut(lastDetail: last)
    }
}

/// The images used last, per Mac.
public enum DebugImageHistory {
    public static let key = "wh.debug.recentImages"
    public static let limit = 6

    public static func recent(_ defaults: UserDefaults = .standard) -> [String] {
        (defaults.stringArray(forKey: key) ?? []).filter { DebugContainer.imageProblem($0) == nil }
    }

    public static func remember(_ image: String, _ defaults: UserDefaults = .standard) {
        guard DebugContainer.imageProblem(image) == nil else { return }
        defaults.set(Array(([image] + recent(defaults).filter { $0 != image }).prefix(limit)), forKey: key)
    }
}
