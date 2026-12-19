import SwiftUI

/// Markdown images in the feed (RN `MarkdownImage.tsx:244-262`, `useThreadFeedMarkdown.tsx:296-298`): a paragraph that is
/// only images draws them; tapping one opens the full-screen media viewer. A workspace image loads through the client and
/// never opens the file screen.
struct ThreadMarkdownImage: Equatable {
    let alt: String
    let source: String

    /// The images of a paragraph made only of `![alt](source)`, or nil when it holds anything else.
    static func imagesOnly(in paragraph: String) -> [ThreadMarkdownImage]? {
        let pattern = #"!\[([^\]\n]*)\]\(([^)\s]+)\)"#
        guard paragraph.contains("!["), let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = paragraph as NSString
        var images: [ThreadMarkdownImage] = []
        var rest = ""
        var cursor = 0
        for match in regex.matches(in: paragraph, range: NSRange(location: 0, length: text.length)) {
            rest += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            images.append(ThreadMarkdownImage(alt: text.substring(with: match.range(at: 1)), source: text.substring(with: match.range(at: 2))))
            cursor = match.range.location + match.range.length
        }
        rest += text.substring(from: cursor)
        guard !images.isEmpty, rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return images
    }

    /// A web image the preview can load.
    var webURL: URL? {
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }
}


private struct ThreadWorkspaceMediaLoaderKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) async throws -> URL)? = nil
}

extension EnvironmentValues {
    /// Loads a workspace image or video for the feed; nil while the client cannot serve workspace media.
    var threadWorkspaceMediaLoader: (@MainActor @Sendable (String) async throws -> URL)? {
        get { self[ThreadWorkspaceMediaLoaderKey.self] }
        set { self[ThreadWorkspaceMediaLoaderKey.self] = newValue }
    }
}

/// The images of one paragraph (RN `MarkdownImage` with `withGallery`, `MarkdownImage.tsx:244-262`): each draws a thumbnail up to
/// 240pt tall; a tap opens the viewer at that image with the paragraph's images as its gallery, and a long-press shows the
/// media actions. A workspace image the client cannot load shows its alt text without a tap; an image never opens the
/// file screen.
struct ThreadMarkdownImageGallery: View {
    @Environment(\.threadWorkspaceMediaLoader) private var workspaceLoader
    let images: [ThreadMarkdownImage]

    var body: some View {
        ThreadMarkdownImageGalleryContent(images: images, loader: ThreadMediaLoader(loadWorkspace: workspaceLoader))
    }
}

private struct ThreadMarkdownImageGalleryContent: View {
    @Environment(\.goatPalette) private var palette
    let images: [ThreadMarkdownImage]
    @StateObject var loader: ThreadMediaLoader
    @State private var presentedIndex: Int?

    init(images: [ThreadMarkdownImage], loader: ThreadMediaLoader) {
        self.images = images
        self._loader = StateObject(wrappedValue: loader)
    }

    private var items: [ThreadMediaItem] {
        ThreadMediaItem.gallery(images, canLoadWorkspace: loader.loadWorkspace != nil)
    }

    var body: some View {
        let items = items
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(images.enumerated()), id: \.offset) { offset, image in
                if let item = items.first(where: { $0.id == offset }) {
                    thumbnail(item)
                } else {
                    Text(image.alt.isEmpty ? image.source : image.alt)
                        .font(.subheadline)
                        .foregroundStyle(palette.foregroundMuted.color)
                }
            }
        }
        .threadMediaViewer(
            isPresented: Binding(get: { presentedIndex != nil }, set: { if !$0 { presentedIndex = nil } }),
            items: items, index: presentedIndex ?? 0, loader: loader
        )
    }

    private func thumbnail(_ item: ThreadMediaItem) -> some View {
        Button { presentedIndex = item.id } label: {
            Group {
                if let url = loader.url(for: item) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let loaded): loaded.resizable().scaledToFit()
                        case .failure: unavailable
                        default: ProgressView().padding(24)
                        }
                    }
                } else if loader.failed.contains(item.id) {
                    unavailable
                } else {
                    ProgressView().padding(24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu { ThreadMediaActions(item: item, url: loader.url(for: item)) }
        .accessibilityLabel(item.title.isEmpty ? "Markdown image" : item.title)
        .accessibilityHint("Touch and hold for media actions")
        .accessibilityAddTraits(.isImage)
        .task { await loader.load(item) }
    }

    private var unavailable: some View {
        Text("Image unavailable").font(.footnote).foregroundStyle(palette.foregroundMuted.color).padding(12)
    }
}
