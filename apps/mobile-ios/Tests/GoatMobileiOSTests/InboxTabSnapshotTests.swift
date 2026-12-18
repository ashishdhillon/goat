import Foundation
import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

#if canImport(UIKit)
import UIKit
#endif

/// Opt-in headless Inbox PNGs. Skips unless `GOAT_SNAPSHOT_DIR` is set, matching ComposerPickerSnapshotTests.
@MainActor
final class InboxTabSnapshotTests: XCTestCase {
    func testWriteInboxLightAndDarkSnapshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["GOAT_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set GOAT_SNAPSHOT_DIR to write evidence PNGs")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        #if canImport(UIKit)
        let populated = PreviewGoatCoreFixtures.sampleSnapshot
        let empty = WorkspaceSnapshot(
            accountInitials: populated.accountInitials,
            activeMachine: populated.activeMachine,
            machines: populated.machines,
            bots: populated.bots,
            threads: populated.threads,
            inboxItems: [],
            librarySections: populated.librarySections,
            hasMoreThreads: populated.hasMoreThreads,
            nextThreadsCursor: populated.nextThreadsCursor
        )
        let shots: [(String, WorkspaceSnapshot, (InboxViewModel) -> Void)] = [
            ("grouped", populated, { _ in }),
            ("expanded-approval", populated, { $0.expandedItemID = "dec-1" }),
            ("expanded-question", populated, { $0.expandedItemID = "dec-ask-2" }),
            ("expanded-decision", populated, { $0.expandedItemID = "dec-decision-3" }),
            ("expanded-handoff", populated, { $0.expandedItemID = "dec-handoff-4" }),
            ("expanded-secret", populated, { $0.expandedItemID = "dec-secret-5" }),
            ("undo", populated, { model in
                guard let item = populated.inboxItems.first(where: { $0.id == "dec-1" }) else { return }
                model.stageApproval(
                    item: item,
                    action: .approve,
                    queue: populated.inboxItems,
                    client: PreviewGoatCoreClient(snapshot: populated)
                )
            }),
            ("focus", populated, { $0.viewMode = .focus }),
            ("empty", empty, { _ in }),
        ]
        var written: [String] = []
        for (theme, palette, scheme) in [
            ("light", GoatColorPalette.light, ColorScheme.light),
            ("dark", GoatColorPalette.dark, ColorScheme.dark),
        ] {
            for (name, snapshot, configure) in shots {
                let client = PreviewGoatCoreClient(snapshot: snapshot)
                let workspace = WorkspaceViewModel(client: client, identity: .preview)
                await workspace.refresh()
                let model = InboxViewModel(scheduler: ManualInboxUndoScheduler())
                configure(model)
                let view = InboxTabView(workspace: workspace, viewModel: model)
                    .environment(\.goatPalette, palette)
                    .environment(\.colorScheme, scheme)
                    .frame(width: 390, height: 844)
                let file = directory.appendingPathComponent("inbox-\(name)-\(theme).png")
                try render(view, size: CGSize(width: 390, height: 844), scheme: scheme, to: file)
                written.append(file.lastPathComponent)
            }
        }
        XCTAssertEqual(written.count, shots.count * 2)
        #else
        _ = directory
        throw XCTSkip("Snapshot rendering needs UIKit")
        #endif
    }

    #if canImport(UIKit)
    private func render<V: View>(_ view: V, size: CGSize, scheme: ColorScheme, to url: URL) throws {
        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        controller.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = controller.overrideUserInterfaceStyle
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            controller.view.layer.render(in: UIGraphicsGetCurrentContext()!)
        }
        let data = try XCTUnwrap(image.pngData())
        try data.write(to: url)
        window.isHidden = true
    }
    #endif
}
