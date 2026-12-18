import SwiftUI

/// Where a fenced block renders (RN `AssistantMarkdownBlocks.tsx:189-241`, `native/EnrichedMarkdownText.tsx:62-80`):
/// `chart-json` draws the chart card, `live-html` the live visual, a closed `mermaid` fence the diagram. `html`,
/// `svg` and everything else stay code blocks, and an open mermaid fence stays code until it closes.
public enum ThreadRichFenceRoute: Equatable, Sendable {
    case chart
    case liveHtml
    case mermaid
    case code

    public static func route(language: String?, isClosed: Bool) -> ThreadRichFenceRoute {
        guard let language, let kind = RichBlockDetector.classifyFenceLanguage(language) else { return .code }
        switch kind {
        case .chartJson: return .chart
        case .liveHtml: return .liveHtml
        case .mermaid: return isClosed ? .mermaid : .code
        case .html, .svg: return .code
        }
    }

    /// True when the markdown ends inside a fence that has not closed yet.
    public static func endsInsideOpenFence(_ markdown: String) -> Bool {
        var open: (char: Character, length: Int)?
        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first == "\u{60}" || first == "~" else { continue }
            let run = line.prefix { $0 == first }.count
            guard run >= 3 else { continue }
            if let current = open {
                if first == current.char, run >= current.length, line.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty {
                    open = nil
                }
            } else {
                open = (first, run)
            }
        }
        return open != nil
    }
}

/// A fenced block drawn by its route.
struct ThreadFencedBlockView: View {
    let language: String?
    let code: String
    let isClosed: Bool
    let insideBorderedSurface: Bool

    var body: some View {
        switch ThreadRichFenceRoute.route(language: language, isClosed: isClosed) {
        case .chart:
            NativeChartCardView(rawJSON: code, isFinal: isClosed)
        case .liveHtml:
            LiveHtmlWebView(fragment: code, isFinal: isClosed)
        case .mermaid:
            MermaidDiagramView(source: code)
        case .code:
            ThreadCodeBlockView(language: language, code: code, insideBorderedSurface: insideBorderedSurface)
        }
    }
}

