import Foundation
import Observation

/// Screen state for RN `ThreadFilesRouteScreen.tsx:100-118,203-225`.
@Observable @MainActor
final class FileScreenViewModel {
    enum Action: Equatable { case preview, source, wordWrap, selectText, copyPath, copyContents, copyPreview, refresh }
    enum State { case loading, directory, content(GoatFileContent), image(Data), failed(String) }
    let threadID: String?
    let client: any GoatCoreClientProtocol
    let path: String
    let presentation: FilePresentation
    var mode: FilePresentation.Mode
    var state: State = .loading
    var wordWrap = false
    var selectingText = false
    var imageRevision = 0
    var imagePresented = false

    /// RN `WorkspaceFileImagePreview.tsx:43-57,80`: only a rendered image opens the viewer.
    func openImage() {
        if case .image = state { imagePresented = true }
    }

    func closeImage() { imagePresented = false }

    init(threadID: String?, client: any GoatCoreClientProtocol, path: String, line: Int?) {
        self.threadID = threadID
        self.client = client
        self.path = path
        presentation = FilePresentation(path: path, line: line)
        mode = presentation.mode
    }

    /// RN `ThreadFilesRouteScreen.tsx:751-824,851-859` selects actions from the current state.
    var actions: [Action] {
        var result: [Action] = []
        if presentation.hasModeSwitch { result += [.preview, .source] }
        if mode == .source {
            result.append(.wordWrap)
            if case .content = state { result.append(.selectText) }
        }
        result.append(.copyPath)
        if case .content(let file) = state { result.append(file.truncated ? .copyPreview : .copyContents) }
        if presentation.isImage { result.append(.refresh) }
        return result
    }

    func load() async {
        state = .loading
        do {
            if try await client.fileKind(threadID: threadID, path: path) == .directory {
                state = .directory
            } else if presentation.isImage {
                let url = try await client.fileAssetURL(threadID: threadID, path: path)
                if url.isFileURL {
                    state = .image(try Data(contentsOf: url))
                } else {
                    let (data, response) = try await URLSession.shared.data(from: url)
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        throw GoatCoreError.rpcFailure(message: "Image could not be loaded.")
                    }
                    state = .image(data)
                }
            } else {
                state = .content(try await client.loadFileContent(threadID: threadID, path: path))
            }
        } catch { state = .failed(error.localizedDescription) }
    }
}
