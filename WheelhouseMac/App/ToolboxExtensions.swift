import Foundation
import WheelhouseKit

/// The tool families Beacon and First Mate add to the shared toolbox: Helm, GitOps, Survey and the resource schemas. All of them read.
@MainActor
enum ToolboxExtensions {
    static func live(registry: ClusterRegistry) -> [any ToolboxExtensionProviding] {
        [HelmToolboxProvider(), GitOpsToolboxProvider(), survey(registry), schema(registry), LogbookToolboxProvider(), drydock(registry)]
    }

    /// One scan when a tool asks; no watch is started, and an open Survey view keeps its own state.
    private static func survey(_ registry: ClusterRegistry) -> SurveyToolboxProvider {
        SurveyToolboxProvider(risks: { await MainActor.run { SurveyHub.shared.risks } }, report: { cluster in
            guard let client = await MainActor.run(body: { registry.session(for: cluster.id).flatMap { $0.credentialsMissing ? nil : $0.client } }) else { return nil }
            return await SurveyEngine.run(await SurveyLoader.load(client: client, clusterID: cluster.id))
        })
    }

    /// The Drydock loaders, run when a tool asks. A tool's check saves no certificate dates.
    private static func drydock(_ registry: ClusterRegistry) -> DrydockToolboxProvider {
        let client: @Sendable (ClusterID) async -> (any KubeClientProtocol)? = { id in
            await MainActor.run { registry.session(for: id).flatMap { $0.credentialsMissing ? nil : $0.client } }
        }
        return DrydockToolboxProvider(
            upgrade: { cluster, target in
                guard let client = await client(cluster.id) else { return nil }
                return await UpgradeCheckLoader.load(client: client, clusterID: cluster.id, target: target)
            },
            certificates: { cluster in
                guard let client = await client(cluster.id) else { return nil }
                return await CertificateLoader.load(client: client, clusterID: cluster.id)
            },
            volumes: { cluster in
                guard let client = await client(cluster.id) else { return nil }
                return await VolumeUsageLoader.load(client: client, clusterID: cluster.id)
            })
    }

    /// The Manifest Editor's own schema stores, so a schema is downloaded once.
    private static func schema(_ registry: ClusterRegistry) -> SchemaToolboxProvider {
        SchemaToolboxProvider { @MainActor cluster in
            guard let session = registry.session(for: cluster.id) else { return nil }
            return await SchemaServices.shared.store(for: session)
        }
    }
}
