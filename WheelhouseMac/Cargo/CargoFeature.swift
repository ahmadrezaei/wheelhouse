import SwiftUI
import WheelhouseKit

enum CargoFeature: WheelhouseFeature {
    static var id: FeatureID { .cargo }
    static var title: String { "Pod Files" }
    static func handles(_ destination: WorkspaceDestination) -> Bool {
        if case .podFiles = destination { return true }
        return false
    }

    @MainActor @ViewBuilder static func makeView(for destination: WorkspaceDestination) -> some View {
        if case .podFiles(let ref) = destination { CargoView(ref: ref).id(ref) }
    }
}
