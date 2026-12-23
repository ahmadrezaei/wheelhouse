import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// "Debug Container…": adds an ephemeral container and opens a shell in it once it runs.
struct DebugContainerSheet: View {
    let pod: ResourceRef
    /// The pane that asked; the shell opens there.
    let router: AppRouter?

    @Environment(ClusterRegistry.self) private var registry
    @Environment(\.dismiss) private var dismiss
    @Environment(AppLockController.self) private var lock: AppLockController?
    @State private var model: DebugContainerModel

    init(pod: ResourceRef, router: AppRouter?) {
        self.pod = pod
        self.router = router
        _model = State(initialValue: DebugContainerModel(pod: pod))
    }

    private var config: ClusterConfig? { registry.config(for: pod.clusterID) }
    private var client: (any KubeClientProtocol)? { registry.session(for: pod.clusterID)?.client }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Debug Container").font(.headline)
                if let config { ContextLine(cluster: config, namespace: pod.namespace, kind: "pod/\(pod.name)") }
            }
            .padding(Spacing.l)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button(closeTitle, role: .cancel) { model.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if model.phase == .form {
                    Button("Continue\u{2026}") {
                        if let config, let client { model.requestConfirmation(config: config, client: client) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.imageProblem != nil)
                }
            }
            .padding(Spacing.l)
        }
        .frame(width: 520, height: 440)
        .confirmSheet($model.confirm)
        .task {
            model.isLocked = { [lock] in lock?.isLocked ?? false }
            await model.load(config: config, client: client)
        }
        .onChange(of: lock?.isLocked ?? false) { _, locked in
            guard locked else { return }
            model.lockEngaged()
            dismiss()
        }
        .onDisappear { model.cancel() }
        .onChange(of: ready) { _, container in
            guard let container, lock?.isLocked != true else { return }
            dismiss()
            router?.push(.shell(pod, container: container))
        }
    }

    /// The new container, once it runs and the confirmation sheet above this one is gone.
    private var ready: String? {
        guard case .running(let container) = model.phase, model.confirm == nil else { return nil }
        return container
    }

    private var closeTitle: String {
        switch model.phase {
        case .waiting: "Stop Waiting"
        case .failed, .unavailable: "Close"
        default: "Cancel"
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("Reading the pod\u{2026}")
        case .unavailable(let why):
            message(why, symbol: "info.circle")
        case .form:
            form
        case .waiting(let detail):
            VStack(spacing: Spacing.m) {
                ProgressView("Waiting for the debug container to start\u{2026}")
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled) }
            }
            .padding(Spacing.xl)
        case .failed(let why):
            message(why, symbol: "xmark.octagon.fill")
        case .running:
            message("Running. Opening a shell\u{2026}", symbol: "checkmark.circle.fill")
        }
    }

    private func message(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).textSelection(.enabled).multilineTextAlignment(.leading).padding(Spacing.xl)
    }

    private var form: some View {
        Form {
            HStack {
                TextField("Image", text: $model.image).autocorrectionDisabled()
                if !model.recentImages.isEmpty {
                    Menu("Recent") { ForEach(model.recentImages, id: \.self) { image in Button(image) { model.image = image } } }
                        .fixedSize()
                        .accessibilityLabel("Recent images")
                }
            }
            if let problem = model.imageProblem { Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Palette.criticalText) }
            Picker("Target container", selection: $model.target) {
                Text("None").tag(String?.none)
                ForEach(model.containers, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            Picker("Access profile", selection: $model.profile) {
                ForEach(DebugProfile.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(model.profile.explanation).font(.footnote).foregroundStyle(.secondary)
            Picker("Time limit", selection: $model.limit) {
                ForEach(DebugTimeLimit.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(DebugContainer.permanenceNote).font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
