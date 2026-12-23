import Foundation
import LocalAuthentication
import Synchronization
import WheelhouseDesktop
import WheelhouseKit
import WheelhouseUI

/// Touch ID or the account password (`deviceOwnerAuthentication`). Automated tests inject their own; none ever calls this.
struct LocalAuthenticator: BeaconAuthenticating {
    func authenticate(reason: String) async throws {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { throw BeaconAuthenticationFailed() }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { throw BeaconAuthenticationFailed() }
        } catch { throw BeaconAuthenticationFailed() }
    }
}

/// The normal mutation path for Beacon change requests (ARCHITECTURE-MAC section 10.2).
///
/// Each request becomes a `ConfirmRequest(origin: .beacon(client:))`. The sheet has no default button, ignores input for one second,
/// runs the server dry-run first where there is one, and (like every non-UI origin) can never skip typing the name on Production, which
/// the policy refuses outright. Its `action` is the only thing here that mutates: it re-checks policy, scope, lock and Beacon state first
/// and then runs the same call the dry-run validated.
@MainActor
final class MacBeaconChanges: BeaconChangeHandling {
    /// Builds the helm adapter and Gangway (both started on first use). nil when this build cannot run helm.
    typealias HelmFactory = @MainActor () async throws -> HelmRunner

    private let registry: ClusterRegistry
    private let presenter: BeaconPresenter
    private let helm: HelmFactory?
    private nonisolated let runsHelm: Bool

    init(registry: ClusterRegistry, presenter: BeaconPresenter, helm: HelmFactory? = nil) {
        self.registry = registry
        self.presenter = presenter
        self.helm = helm
        runsHelm = helm != nil
    }

    nonisolated func supports(_ tool: ChangeTool) -> Bool {
        switch tool {
        case .applyManifest, .patch, .scale, .restartRollout, .delete, .gitopsSync: true
        case .helmRollback: runsHelm
        }
    }

    nonisolated func perform(_ request: BeaconChangeRequest, cluster: ClusterConfig, client: BeaconClientRef,
                             recheck: @escaping @Sendable () async -> String?) async -> BeaconChangeOutcome {
        return await run(request, cluster: cluster, client: client, recheck: recheck)
    }

    /// How a request ended, and whether its write is still going.
    @MainActor
    final class Result {
        private(set) var outcome: BeaconChangeOutcome?
        private(set) var isExecuting = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func begin() {
            isExecuting = true
            outcome = nil                 // a second try after a failure
        }
        func end(_ outcome: BeaconChangeOutcome) {
            self.outcome = outcome
            isExecuting = false
            let waiting = waiters
            waiters = []
            waiting.forEach { $0.resume() }
        }
        /// Returns when no write is running. Deliberately not cancellable: a client must never be told that a change did not happen while
        /// it is still being made (a cancelled task would end a sleep loop at once).
        func settled() async {
            guard isExecuting else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// One request made concrete against the cluster: what the sheet adds, and the calls behind it. Making one changes nothing.
    struct Operation {
        var facts: [ConfirmRequest.Fact] = []
        /// Replaces the request's own sentence when the cluster knows better (which revision "the previous one" is).
        var summary: String?
        var dryRun: (@MainActor @Sendable () async throws -> String)?
        var apply: @MainActor @Sendable () async throws -> JSONValue
    }

    private func run(_ request: BeaconChangeRequest, cluster: ClusterConfig, client: BeaconClientRef,
                     recheck: @escaping @Sendable () async -> String?) async -> BeaconChangeOutcome {
        guard let session = registry.session(for: cluster.id) else { return .refused("The cluster is not connected.") }
        let operation: Operation
        do { operation = try await prepare(request, cluster: cluster, client: client, kube: session.client) } catch { return .failed(Self.message(error)) }
        let result = Result()
        let sheet = Self.confirmRequest(for: request, operation: operation, cluster: cluster, client: client, recheck: recheck, result: result)
        // Cancellation (client cancelled, timeout, Beacon stopped, lock) withdraws the sheet; once the write started it finishes.
        await presenter.confirm(sheet)
        await result.settled()
        return result.outcome ?? .declined
    }

    static func confirmRequest(for request: BeaconChangeRequest, operation: Operation, cluster: ClusterConfig, client: BeaconClientRef,
                               recheck: @escaping @Sendable () async -> String?, result: Result) -> ConfirmRequest {
        var facts = request.facts.map { ConfirmRequest.Fact($0.label, $0.value) } + operation.facts
        // The sheet shows what the APP knows. The client's own name is a label, and it is shown as one.
        facts.append(ConfirmRequest.Fact("Client (as it calls itself)", client.label))
        if case .applyManifest(_, let kind, _, _) = request, kind.group == "rbac.authorization.k8s.io" || !kind.namespaced {
            facts.append(ConfirmRequest.Fact("Warning", kind.namespaced ? "This changes access control." : "This object is cluster-scoped."))
        }
        let dryRun = operation.dryRun.map { check in
            { @MainActor @Sendable () async -> DryRunOutcome in
                do { return .passed(try await check()) } catch { return .failed(message(error)) }
            }
        }
        return ConfirmRequest(
            title: "\(request.verb) \(request.resource)?",
            message: "\(client.label) asks to: \(operation.summary ?? request.summary)",
            verb: request.verb, isDestructive: request.isDestructive, cluster: cluster, namespace: request.namespace, resource: request.resource,
            confirmationText: request.confirmationText, facts: facts, origin: .beacon(client: client.id),
            dryRun: dryRun,
            action: {
                // Executing from here on: a cancel no longer abandons the call, even while the re-check runs.
                result.begin()
                if let reason = await recheck() {
                    result.end(.refused(reason))
                    throw BeaconRefused(reason: reason)
                }
                do { result.end(.applied(try await operation.apply())) } catch {
                    result.end(.failed(message(error)))
                    throw error
                }
            })
    }

    struct BeaconRefused: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// A request that cannot be carried out, with the reason for the client.
    struct NotPossible: LocalizedError {
        let reason: String
        init(_ reason: String) { self.reason = reason }
        var errorDescription: String? { reason }
    }

    private static func message(_ error: any Error) -> String { (error as? KubeError)?.summary ?? error.localizedDescription }

    // MARK: Operations

    func prepare(_ request: BeaconChangeRequest, cluster: ClusterConfig, client: BeaconClientRef, kube: any KubeClientProtocol) async throws -> Operation {
        switch request {
        case .helmRollback(let release, let namespace, let revision):
            guard let helm else { throw NotPossible("Helm rollback is not available in this build.") }
            return try await Self.rollback(release: release, namespace: namespace, revision: revision, cluster: cluster, client: client, kube: kube, helm: helm)
        case .gitopsSync(let controller, let kind, let name, let namespace):
            return try await Self.sync(controller: controller, kind: kind, name: name, namespace: namespace, kube: kube)
        default:
            return Operation(dryRun: {
                _ = try await Self.execute(request, on: kube, dryRun: true)
                return "The server accepted the change in a dry run."
            }, apply: { try await Self.execute(request, on: kube, dryRun: false) })
        }
    }

    /// The same call for the dry-run and the real run. The result says what was done: the object the server sends back can hold
    /// plain-text credentials (environment variables, arguments), so it never goes to the client.
    static func execute(_ request: BeaconChangeRequest, on kube: any KubeClientProtocol, dryRun: Bool) async throws -> JSONValue {
        let options = MutationOptions(dryRun: dryRun)
        switch request {
        case .scale(let kind, let name, let namespace, let replicas):
            _ = try await kube.scale(kind, name: name, namespace: namespace, replicas: replicas, options: options)
            return ["scaled": .string("\(kind.kind.lowercased())/\(name)"), "replicas": .int(replicas)]
        case .restartRollout(let kind, let name, let namespace):
            _ = try await kube.restartRollout(kind, name: name, namespace: namespace, options: options)
            return ["restarted": .string("\(kind.kind.lowercased())/\(name)")]
        case .delete(let kind, let name, let namespace):
            try await kube.delete(kind, name: name, namespace: namespace, options: DeleteOptions(dryRun: dryRun))
            return ["deleted": .string("\(kind.kind.lowercased())/\(name)")]
        case .patch(let kind, let name, let namespace, let type, let body):
            let patch: KubePatch
            switch (type, body) {
            case ("json", .array(let ops)): patch = .json(ops)
            case ("merge", .object): patch = .merge(body)
            case ("strategic", .object): patch = .strategicMerge(body)
            default: throw KubeError.unsupported("Bad patch.")
            }
            _ = try await kube.patch(kind, name: name, namespace: namespace, patch: patch, options: options)
            return ["patched": .string("\(kind.kind.lowercased())/\(name)")]
        case .applyManifest(let document, let kind, let name, let namespace):
            _ = try await kube.patch(kind, name: name, namespace: namespace, patch: .apply(document), options: options)
            return ["applied": .string("\(kind.kind.lowercased())/\(name)")]
        case .helmRollback, .gitopsSync:
            throw KubeError.unsupported("This change has its own path.")
        }
    }
}
