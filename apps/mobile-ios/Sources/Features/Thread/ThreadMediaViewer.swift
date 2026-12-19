import SwiftUI
#if canImport(AVKit)
import AVKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// The kind of media a path names, by extension (RN `resolveMarkdownMediaPreview`: images and video open the media viewer,
/// anything else is a file).
enum ThreadMediaKind: Equatable {
    case image, video, file

    init(path: String) {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        let ext = (clean as NSString).pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"].contains(ext) {
            self = .image
        } else if ["mp4", "mov", "m4v", "webm"].contains(ext) {
            self = .video
        } else {
            self = .file
        }
    }
}

/// One item of the media viewer: a web URL, or a workspace path the client loads.
struct ThreadMediaItem: Identifiable, Equatable {
    enum Source: Equatable {
        case web(URL)
        case workspace(path: String)
    }

    let id: Int
    let title: String
    let source: Source
    let kind: ThreadMediaKind

    /// What the loader caches by: the same image loads once whatever its position in a gallery.
    var sourceKey: String {
        switch source {
        case .web(let url): "web:" + url.absoluteString
        case .workspace(let path): "workspace:" + path
        }
    }

    /// RN's media actions for this item (`apps/mobile/src/state/mediaActions.ts:168-236`): copy its path or URL, copy the
    /// image, save or share.
    var actionTitles: [String] {
        var titles: [String]
        switch source {
        case .web: titles = ["Copy URL"]
        case .workspace: titles = ["Copy relative path"]
        }
        if kind == .image { titles.append("Copy image") }
        titles.append("Save or share")
        return titles
    }

    /// The viewer items for a paragraph's images, ids by position: web images always, workspace images only when the client
    /// can load workspace media. An image never becomes a file-screen destination (P5B1-04).
    static func gallery(_ images: [ThreadMarkdownImage], canLoadWorkspace: Bool) -> [ThreadMediaItem] {
        images.enumerated().compactMap { offset, image in item(image, id: offset, canLoadWorkspace: canLoadWorkspace) }
    }

    /// The viewer's gallery when `selected` is tapped: the message's images in order, each source once, videos left out,
    /// and the tapped image kept (first when the group lacks it); a tapped video opens alone (RN `filePreviewGallery`,
    /// `lib/filePreviewGallery.ts:38-51`, over `messageImageGallery`). Nil when the tapped image cannot open.
    static func viewerGallery(
        selected: ThreadMarkdownImage, group: [ThreadMarkdownImage], canLoadWorkspace: Bool
    ) -> (items: [ThreadMediaItem], index: Int)? {
        guard let tapped = item(selected, id: 0, canLoadWorkspace: canLoadWorkspace) else { return nil }
        guard tapped.kind == .image else { return ([tapped], 0) }
        var seen = Set<String>()
        var members: [ThreadMediaItem] = []
        for image in group {
            guard let member = item(image, id: 0, canLoadWorkspace: canLoadWorkspace), member.kind == .image,
                  seen.insert(member.sourceKey).inserted else { continue }
            members.append(member.sourceKey == tapped.sourceKey ? tapped : member)
        }
        if !seen.contains(tapped.sourceKey) { members.insert(tapped, at: 0) }
        let items = members.enumerated().map { offset, member in
            ThreadMediaItem(id: offset, title: member.title, source: member.source, kind: member.kind)
        }
        let index = items.firstIndex { $0.sourceKey == tapped.sourceKey } ?? 0
        return (items, index)
    }

    private static func item(_ image: ThreadMarkdownImage, id: Int, canLoadWorkspace: Bool) -> ThreadMediaItem? {
        if let url = image.webURL {
            let kind = ThreadMediaKind(path: url.path)
            return ThreadMediaItem(id: id, title: image.alt, source: .web(url), kind: kind == .file ? .image : kind)
        }
        guard canLoadWorkspace, case .file(let path, _) = ThreadFeedLink.classify(image.source) else { return nil }
        let kind = ThreadMediaKind(path: path)
        return ThreadMediaItem(id: id, title: image.alt, source: .workspace(path: path), kind: kind == .file ? .image : kind)
    }
}

/// Loads an item into a local or remote URL the viewer can draw: web items as they are, workspace items through the client.
@MainActor
final class ThreadMediaLoader: ObservableObject {
    let loadWorkspace: (@MainActor @Sendable (String) async throws -> URL)?
    @Published private(set) var urls: [String: URL] = [:]
    @Published private(set) var failed: Set<String> = []
    private var inFlight: [String: Task<URL, any Error>] = [:]

    init(loadWorkspace: (@MainActor @Sendable (String) async throws -> URL)?) {
        self.loadWorkspace = loadWorkspace
    }

    func url(for item: ThreadMediaItem) -> URL? {
        if case .web(let url) = item.source { return url }
        return urls[item.sourceKey]
    }

    func hasFailed(_ item: ThreadMediaItem) -> Bool { failed.contains(item.sourceKey) }

    func load(_ item: ThreadMediaItem) async {
        let key = item.sourceKey
        guard case .workspace(let path) = item.source, urls[key] == nil, !failed.contains(key), let loadWorkspace else { return }
        // A thumbnail and a viewer page asking at once share one request.
        let task = inFlight[key] ?? Task { try await loadWorkspace(path) }
        inFlight[key] = task
        do { urls[key] = try await task.value } catch { failed.insert(key) }
        inFlight[key] = nil
    }
}

/// RN `MediaImagePreview` (`apps/mobile/src/components/MediaImagePreview.tsx`): full screen on black, the gallery paged,
/// a header with the title, "n / total" when there are several, the media actions and Close; double tap zooms and a
/// downward swipe closes.
struct ThreadMediaViewer: View {
    @Environment(\.dismiss) private var dismiss
    let items: [ThreadMediaItem]
    @State var index: Int
    @ObservedObject var loader: ThreadMediaLoader
    @State private var dragOffset: CGFloat = 0
    @State private var zoomed = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(1 - min(abs(dragOffset) / 400, 0.6)).ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(items) { item in
                    page(item).tag(item.id)
                }
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
            .offset(y: dragOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onChanged { value in
                        guard !zoomed, abs(value.translation.height) > abs(value.translation.width) else { return }
                        dragOffset = value.translation.height
                    }
                    .onEnded { value in
                        if !zoomed, abs(value.translation.height) > 120 { dismiss() } else { withAnimation(.snappy) { dragOffset = 0 } }
                    }
            )
            ThreadMediaViewerHeader(
                items: items, index: index, url: current.flatMap { loader.url(for: $0) }, onClose: { dismiss() }
            )
        }
    }

    private var current: ThreadMediaItem? { items.first { $0.id == index } }

    @ViewBuilder
    private func page(_ item: ThreadMediaItem) -> some View {
        Group {
            if let url = loader.url(for: item), item.kind == .video {
                #if canImport(AVKit)
                ThreadVideoPage(url: url, title: item.title)
                #endif
            } else if let url = loader.url(for: item) {
                ThreadZoomableImage(url: url, title: item.title, zoomed: $zoomed)
            } else if loader.hasFailed(item) {
                Text("Image unavailable").foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await loader.load(item) }
    }
}

/// The viewer's header: the current item's title, "n / total" when the gallery has several items, the media actions and
/// Close.
struct ThreadMediaViewerHeader: View {
    let items: [ThreadMediaItem]
    let index: Int
    let url: URL?
    let onClose: () -> Void

    private var current: ThreadMediaItem? { items.first { $0.id == index } }

    var body: some View {
        HStack(spacing: 8) {
            Text(current.map { $0.title.isEmpty ? "Image" : $0.title } ?? "Image")
                .font(.body)
                .foregroundStyle(.white)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if items.count > 1, let position = items.firstIndex(where: { $0.id == index }) {
                Text("\(position + 1) / \(items.count)")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .accessibilityLabel("Image \(position + 1) of \(items.count)")
            }
            if let current {
                ThreadMediaActionsMenu(item: current, url: url)
                    .foregroundStyle(.white)
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 20)).foregroundStyle(.white).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close image")
        }
        .padding(.horizontal, 12)
        .background(Color.black.opacity(0.7).ignoresSafeArea(edges: .top))
    }
}

#if canImport(AVKit)
/// A video page; the player lives in state so a re-render (a drag, a page change) does not restart playback.
private struct ThreadVideoPage: View {
    let title: String
    @State private var player: AVPlayer

    init(url: URL, title: String) {
        self.title = title
        self._player = State(initialValue: AVPlayer(url: url))
    }

    var body: some View {
        VideoPlayer(player: player)
            .accessibilityLabel(title.isEmpty ? "Video" : title)
            .onDisappear { player.pause() }
    }
}
#endif

/// One page of the viewer: fitted, pinch and double tap to zoom.
private struct ThreadZoomableImage: View {
    let url: URL
    let title: String
    @Binding var zoomed: Bool
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        AsyncImage(url: url) { phase in
            if case .success(let loaded) = phase {
                loaded.resizable().scaledToFit()
                    .scaleEffect(min(max(scale * pinch, 1), 6))
                    .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { value in
                            scale = min(max(scale * value.magnification, 1), 6)
                            zoomed = scale > 1
                        })
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.5 }
                        zoomed = scale > 1
                    }
                    .accessibilityLabel(title.isEmpty ? "Image" : title)
            } else if case .failure = phase {
                Text("Image unavailable").foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView().tint(.white)
            }
        }
    }
}

/// RN `MediaActionsMenu`: the item's actions in a menu (viewer header) or a context menu (thumbnail long-press).
struct ThreadMediaActionsMenu: View {
    let item: ThreadMediaItem
    let url: URL?

    var body: some View {
        Menu {
            ThreadMediaActions(item: item, url: url)
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 20)).frame(width: 44, height: 44)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Media actions")
    }
}

/// The action buttons themselves, shared by the menu and the thumbnail's context menu.
struct ThreadMediaActions: View {
    @Environment(\.goatHaptics) private var haptics
    let item: ThreadMediaItem
    let url: URL?

    var body: some View {
        switch item.source {
        case .web(let webURL):
            Button("Copy URL", systemImage: "link") { copyText(webURL.absoluteString) }
        case .workspace(let path):
            Button("Copy relative path", systemImage: "doc.on.doc") { copyText(path) }
        }
        if item.kind == .image, let url {
            Button("Copy image", systemImage: "photo.on.rectangle") {
                Task {
                    #if canImport(UIKit)
                    if let data = try? await URLSession.shared.data(from: url).0, let image = UIImage(data: data) {
                        UIPasteboard.general.image = image
                        haptics?.selectionTick()
                    }
                    #endif
                }
            }
        }
        if let url {
            ShareLink("Save or share", item: url)
        }
    }

    private func copyText(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
        haptics?.selectionTick()
    }
}

extension View {
    func threadMediaViewer(isPresented: Binding<Bool>, items: [ThreadMediaItem], index: Int, loader: ThreadMediaLoader) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { ThreadMediaViewer(items: items, index: index, loader: loader) }
        #else
        sheet(isPresented: isPresented) { ThreadMediaViewer(items: items, index: index, loader: loader) }
        #endif
    }
}
