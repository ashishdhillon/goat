import Observation
import SwiftUI

/// The RN `ArtifactViewer` route (`Stack.tsx:667-673`) on the native navigator. Params use RN's keys:
/// `environmentId`, `machineLabel`, `artifactId`, `version`, `showActions` (`ArtifactViewerScreen.tsx:24-31`).
public enum ArtifactViewerDestination {
    public static func route(for viewer: ArtifactViewerRoute) -> GoatRoute {
        var values = [
            "environmentId": viewer.machineID,
            "machineLabel": viewer.machineLabel,
            "artifactId": viewer.artifactID,
        ]
        if let version = viewer.version { values["version"] = String(version) }
        if viewer.showActions { values["showActions"] = "true" }
        return .artifactViewer(GoatRouteParams(values))
    }

    public static func viewerRoute(from params: GoatRouteParams) -> ArtifactViewerRoute? {
        guard let machineID = params["environmentId"], !machineID.isEmpty,
              let artifactID = params["artifactId"], !artifactID.isEmpty else { return nil }
        return ArtifactViewerRoute(
            machineID: machineID,
            machineLabel: params["machineLabel"] ?? "",
            artifactID: artifactID,
            version: params["version"].flatMap(Int.init),
            showActions: params["showActions"] == "true"
        )
    }

    /// The registered screen for a navigator route (one line in `GoatAppDestinations`).
    @MainActor
    @ViewBuilder
    public static func view(for route: GoatRoute, workspace: WorkspaceViewModel) -> some View {
        if case .artifactViewer(let params) = route, let viewer = viewerRoute(from: params) {
            ArtifactViewerScreen(route: viewer, workspace: workspace)
        }
    }
}

/// RN `artifactNoticeStore` (`artifactNoticeStore.ts`): one app-wide line such as "Artifact deleted", shown as a
/// toast and cleared after 4 s (`ArtifactNotice.tsx:8-14`).
@Observable
@MainActor
public final class ArtifactNoticeCenter {
    public static let shared = ArtifactNoticeCenter()
    public var message: String?

    public init() {}
}

/// The pushed Artifact screen: one viewer model per route, following that machine's connection.
struct ArtifactViewerScreen: View {
    @State private var model: ArtifactViewerModel
    @Bindable var workspace: WorkspaceViewModel

    init(route: ArtifactViewerRoute, workspace: WorkspaceViewModel) {
        _model = State(initialValue: ArtifactViewerModel(route: route, client: GoatLibraryClientResolver.resolveArtifacts(workspace.client)))
        self.workspace = workspace
    }

    var body: some View {
        let machine = workspace.snapshot?.machines.first(where: { $0.id == model.route.machineID })
        ArtifactViewerView(
            model: model,
            connected: machine.map(LibraryTabModel.isConnected) ?? false,
            connecting: machine.map(LibraryTabModel.isConnecting) ?? false,
            onDeleted: {
                ArtifactNoticeCenter.shared.message = "Artifact deleted"
                workspace.navigator.goBack()
            }
        )
    }
}
