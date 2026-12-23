import WheelhouseKit

extension ClusterConfig {
    /// Browsing files runs commands in the container, so it follows the exec rule.
    var allowsPodFiles: Bool { !readOnly || allowExecInReadOnly }
}
