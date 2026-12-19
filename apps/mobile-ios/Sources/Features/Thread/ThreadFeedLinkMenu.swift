import SwiftUI

/// The long-press menu of a thread or file link in the feed (RN `useThreadFeedMarkdown.tsx:298-380`, `fileChipMenu.ts:28-87`).
/// RN's skill references (View instructions, Copy skill) have no native counterpart yet, and RN's file "Save or share" needs a
/// workspace file download the native client does not offer, so neither appears.
struct ThreadFeedLinkMenu: Equatable, Identifiable {
    enum Action: Equatable {
        case openThread(URL)
        case copyLink(String)
        case copyFullPath(String)
        case copyRelativePath(String)
        case openFile(path: String, line: Int?)

        var title: String {
            switch self {
            case .openThread: "Open thread"
            case .copyLink: "Copy link"
            case .copyFullPath: "Copy full path"
            case .copyRelativePath: "Copy relative path"
            case .openFile: "Open in file viewer"
            }
        }

        var systemImage: String {
            switch self {
            case .openThread: "text.bubble"
            case .copyLink: "link"
            case .copyFullPath, .copyRelativePath: "doc.on.doc"
            case .openFile: "doc.text"
            }
        }
    }

    let id: String
    let title: String
    let actions: [Action]

    /// The menu for one link, or nil when RN offers none (web, mail and other links).
    static func menu(href: String, label: String, workspaceRoot: String?, canOpenFile: Bool) -> ThreadFeedLinkMenu? {
        if let url = URL(string: href), ThreadInlineMarkdownRenderer.extractThreadID(from: url) != nil {
            let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return ThreadFeedLinkMenu(id: href, title: title.isEmpty ? "Thread" : title, actions: [.openThread(url), .copyLink(href)])
        }
        guard case .file(let path, let line) = ThreadFeedLink.classify(href) else { return nil }
        let resolved = ThreadWorkspacePath.resolve(path, root: workspaceRoot)
        var actions: [Action] = []
        if let fullPath = resolved.fullPath { actions.append(.copyFullPath(fullPath)) }
        if let relativePath = resolved.relativePath { actions.append(.copyRelativePath(relativePath)) }
        if canOpenFile { actions.append(.openFile(path: path, line: line)) }
        guard let title = resolved.fullPath ?? resolved.relativePath else { return nil }
        return ThreadFeedLinkMenu(id: href, title: title, actions: actions)
    }

    /// The menus of a paragraph's links, in order, each link once.
    static func menus(in spans: [MarkdownInlineSpan], workspaceRoot: String?, canOpenFile: Bool) -> [ThreadFeedLinkMenu] {
        var seen = Set<String>()
        return spans.compactMap { span in
            let link: (label: String, href: String)
            switch span {
            case .link(let label, let href), .threadReference(let label, let href): link = (label, href)
            default: return nil
            }
            guard seen.insert(link.href).inserted else { return nil }
            return menu(href: link.href, label: link.label, workspaceRoot: workspaceRoot, canOpenFile: canOpenFile)
        }
    }
}

extension View {
    /// Long-press menus for the links of a paragraph, one section per link. SwiftUI text has no per-link menu, so the menu
    /// belongs to the paragraph; a paragraph without such links keeps text selection.
    @ViewBuilder
    func threadFeedLinkMenus(_ menus: [ThreadFeedLinkMenu], perform: @escaping (ThreadFeedLinkMenu.Action) -> Void) -> some View {
        if menus.isEmpty {
            self
        } else {
            contextMenu {
                ForEach(menus) { menu in
                    Section(menu.title) {
                        ForEach(Array(menu.actions.enumerated()), id: \.offset) { _, action in
                            Button(action.title, systemImage: action.systemImage) { perform(action) }
                        }
                    }
                }
            }
        }
    }
}
