import ImageIO
import SwiftUI

/// RN's diagram tap (`apps/mobile/src/native/MermaidCodeBlock.tsx:153-198`): the rendered diagram is exported as a PNG and
/// opens in the media viewer, titled "Mermaid diagram".
enum MermaidDiagramExport {
    /// Renders `content` at 3x into a PNG in the temporary folder and returns its URL, or nil when rendering fails.
    @MainActor
    static func png<Content: View>(_ content: Content, palette: GoatColorPalette, colorScheme: ColorScheme, width: CGFloat = 800) -> URL? {
        let renderer = ImageRenderer(content: content
            .frame(width: width)
            .padding(16)
            .background(palette.card.color)
            .environment(\.goatPalette, palette)
            .environment(\.colorScheme, colorScheme))
        renderer.scale = 3
        guard let image = renderer.cgImage else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mermaid-diagram-\(UUID().uuidString).png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? url : nil
    }

    /// The viewer item for an exported diagram.
    static func viewerItem(_ url: URL) -> ThreadMediaItem {
        ThreadMediaItem(id: 0, title: "Mermaid diagram", source: .web(url), kind: .image)
    }
}
