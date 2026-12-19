import SwiftUI

struct FilesRouteScreen: View {
    @State private var viewModel: FilesBrowserViewModel
    init(context: GoatFilesContext, client: any GoatCoreClientProtocol) {
        _viewModel = State(initialValue: FilesBrowserViewModel(context: context, client: client))
    }
    var body: some View { FilesBrowserView(viewModel: viewModel) }
}

struct FileRouteScreen: View {
    @State private var viewModel: FileScreenViewModel
    init(context: GoatFilesContext, path: String, line: Int?, client: any GoatCoreClientProtocol) {
        let scope = FilesScope(
            environmentId: context.environmentId, threadId: context.threadId, projectId: context.projectId, cwd: context.cwd
        )
        _viewModel = State(initialValue: FileScreenViewModel(scope: scope, client: client, path: path, line: line))
    }
    var body: some View { FileScreen(viewModel: viewModel) }
}

struct DirectoryFileScreen: View {
    @State private var viewModel: FilesBrowserViewModel
    init(scope: FilesScope, path: String, client: any GoatCoreClientProtocol) {
        let model = FilesBrowserViewModel(scope: scope, client: client)
        model.currentDirectoryPath = path
        _viewModel = State(initialValue: model)
    }
    var body: some View { FilesBrowserView(viewModel: viewModel) }
}
