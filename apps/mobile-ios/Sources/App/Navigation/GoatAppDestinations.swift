import SwiftUI

/// The one place feature lanes register the native screen for an RN route (charter section 4: one line per
/// route is the hook a lane adds outside its own files). Runs after `WorkspaceViewModel`'s own
/// registrations, so a line here replaces them. Example:
///
/// ```swift
/// registry.register(.settingsUsage) { _ in UsageScreenView(client: workspace.client) }
/// registry.register(.gitOverview) { route in
///     if case .gitOverview(let ref) = route { GitOverviewSheet(thread: ref, client: workspace.client) }
/// }
/// ```
///
/// Routes with no line here and no workspace registration are refused by `GoatNavigator` (assertion in
/// Debug), and entry points that RN only shows for working screens stay hidden.
@MainActor
public enum GoatAppDestinations {
    public static func register(into registry: GoatDestinationRegistry, workspace: WorkspaceViewModel) {
        registry.register(.threadFiles) { route in if case .threadFiles(let context) = route { FilesRouteScreen(context: context, client: workspace.client) } }
        registry.register(.projectFiles) { route in if case .projectFiles(let environmentId, let projectId, let cwd, let projectName) = route { FilesRouteScreen(context: GoatFilesContext(environmentId: environmentId, projectId: projectId, cwd: cwd, projectName: projectName), client: workspace.client) } }
        registry.register(.threadFile) { route in if case .threadFile(let context, let path, let line) = route { FileRouteScreen(context: context, path: path, line: line, client: workspace.client) } }
        registry.register(.threadTerminal) { route in if case .threadTerminal(let ref, let target) = route { TerminalRouteScreen(ref: ref, target: target, client: workspace.client) } }
    }
}
