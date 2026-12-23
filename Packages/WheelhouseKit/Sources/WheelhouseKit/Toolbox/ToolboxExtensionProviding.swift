import Foundation

/// The tool families that plug into the toolbox.
public enum ToolFamily: String, Sendable, CaseIterable {
    case helm, gitops, survey, schema, logbook, drydock
}

public extension ReadTool {
    /// The family of a tool that a ``ToolboxExtensionProviding`` supplies; nil for the tools the toolbox implements itself.
    var family: ToolFamily? {
        switch self {
        case .helmRelease, .helmListReleases, .helmGetRelease: .helm
        case .gitopsStatus: .gitops
        case .surveyFindings: .survey
        case .explainField: .schema
        case .whatChanged: .logbook
        case .upgradeCheck, .certificateExpiry, .volumeUsage: .drydock
        default: nil
        }
    }
}

/// Plug-in point for a tool family: one file with a conforming type, which the app passes to ``ClusterToolbox/init(source:policy:redactor:extensions:)``.
///
/// The provider is called only after the permission gate, so a hidden or ask-pending cluster never reaches it. It gets
/// read-only access and the redactor; whatever it returns still passes through the redactor and the 48 KB limiter.
public protocol ToolboxExtensionProviding: Sendable {
    /// The tools this provider answers.
    var tools: Set<ReadTool> { get }
    func call(_ tool: ReadTool, cluster: ClusterConfig, access: ReadOnlyKubeAccess, input: JSONValue, redactor: Redactor) async throws -> JSONValue
}
