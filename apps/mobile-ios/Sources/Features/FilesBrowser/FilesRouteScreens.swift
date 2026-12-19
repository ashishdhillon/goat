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
        _viewModel = State(initialValue: FileScreenViewModel(threadID: context.threadId, client: client, path: path, line: line))
    }
    var body: some View { FileScreen(viewModel: viewModel) }
}

struct DirectoryFileScreen: View {
    @State private var viewModel: FilesBrowserViewModel
    init(threadID: String?, path: String, client: any GoatCoreClientProtocol) {
        let model = FilesBrowserViewModel(threadID: threadID, client: client)
        model.currentDirectoryPath = path
        _viewModel = State(initialValue: model)
    }
    var body: some View { FilesBrowserView(viewModel: viewModel) }
}
