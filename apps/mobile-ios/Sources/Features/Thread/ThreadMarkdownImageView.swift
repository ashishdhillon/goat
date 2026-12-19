import SwiftUI

/// Markdown images in the feed (RN `MarkdownImage.tsx:244-262`, `useThreadFeedMarkdown.tsx:296-298`): a paragraph that is
/// only images draws them; tapping a web image opens the full-screen preview, and a workspace image opens its file.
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

/// One image in a reply: a thumbnail up to 240pt tall that opens the preview, or the file for a workspace image.
struct ThreadMarkdownImageView: View {
    @Environment(\.goatPalette) private var palette
    @Environment(\.goatOpenFeedFile) private var openFeedFile
    let image: ThreadMarkdownImage
    @State private var isPreviewing = false

    var body: some View {
        if let url = image.webURL {
            Button { isPreviewing = true } label: {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let loaded):
                        loaded.resizable().scaledToFit()
                    case .failure:
                        Text("Image unavailable").font(.footnote).foregroundStyle(palette.foregroundMuted.color).padding(12)
                    default:
                        ProgressView().padding(24)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(image.alt.isEmpty ? "Markdown image" : image.alt)
            .accessibilityAddTraits(.isImage)
            .threadMediaPreview(isPresented: $isPreviewing, url: url, title: image.alt)
        } else if case .file(let path, let line) = ThreadFeedLink.classify(image.source), let openFeedFile {
            Button { openFeedFile(path, line) } label: {
                Label(image.alt.isEmpty ? path : image.alt, systemImage: "photo")
                    .font(.subheadline)
                    .foregroundStyle(palette.focus.color)
            }
            .buttonStyle(.plain)
        } else {
            // No way to load or open it here: the alt text keeps its place, without a tap.
            Text(image.alt.isEmpty ? image.source : image.alt)
                .font(.subheadline)
                .foregroundStyle(palette.foregroundMuted.color)
        }
    }
}

/// Full-screen image preview (RN `MediaImagePreview`): the image fitted on black, pinch to zoom, double tap to reset,
/// Close at the top trailing edge.
struct ThreadMediaPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let title: String
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            AsyncImage(url: url) { phase in
                if case .success(let loaded) = phase {
                    loaded.resizable().scaledToFit()
                        .scaleEffect(min(max(scale * pinch, 1), 6))
                        .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                            .onEnded { value in scale = min(max(scale * value.magnification, 1), 6) })
                        .onTapGesture(count: 2) { withAnimation(.snappy) { scale = 1 } }
                        .accessibilityLabel(title.isEmpty ? "Image" : title)
                } else if case .failure = phase {
                    Text("Image unavailable").foregroundStyle(.white.opacity(0.7))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .padding(12)
        }
    }
}

extension View {
    func threadMediaPreview(isPresented: Binding<Bool>, url: URL, title: String) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { ThreadMediaPreviewView(url: url, title: title) }
        #else
        sheet(isPresented: isPresented) { ThreadMediaPreviewView(url: url, title: title) }
        #endif
    }
}
