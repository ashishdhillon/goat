import Foundation
import Observation
import SwiftUI

@available(*, deprecated, message: "Legacy trunk bridge until PR #6524/#6561 removes ThreadDevSurfaceSheet")
@MainActor
@Observable
public final class DiffViewerViewModel {
    public let threadID: String?
    public let initialScope: DiffScope
    public let initialFilePath: String?
    public let client: any GoatCoreClientProtocol

    public var threadRef: GoatThreadRef {
        GoatThreadRef(environmentId: "default", threadId: threadID ?? "default")
    }

    public init(
        threadID: String? = nil,
        initialScope: DiffScope = .workingTree,
        initialFilePath: String? = nil,
        client: any GoatCoreClientProtocol
    ) {
        self.threadID = threadID
        self.initialScope = initialScope
        self.initialFilePath = initialFilePath
        self.client = client
    }
}

@available(*, deprecated, message: "Legacy trunk bridge until PR #6524/#6561 removes ThreadDevSurfaceSheet")
public struct DiffViewerView: View {
    public let viewModel: DiffViewerViewModel

    public init(viewModel: DiffViewerViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            ThreadReviewScreen(thread: viewModel.threadRef, client: viewModel.client)
        }
    }
}
