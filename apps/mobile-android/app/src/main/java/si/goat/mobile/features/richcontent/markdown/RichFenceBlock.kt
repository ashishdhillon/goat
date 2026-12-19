package si.goat.mobile.features.richcontent.markdown

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import si.goat.mobile.features.richcontent.LocalRichContentScope
import si.goat.mobile.features.richcontent.chart.NativeChartCard
import si.goat.mobile.features.richcontent.code.HighlightedCodeBlock
import si.goat.mobile.features.richcontent.livehtml.LiveVisualCard
import si.goat.mobile.features.richcontent.livehtml.parseLiveVisualFenceMeta
import si.goat.mobile.features.richcontent.mermaid.MermaidCodeBlock

/**
 * One fenced block of a reply, drawn the way RN draws it:
 * - `live-html` -> the live visual web view (AssistantMarkdownBlocks.tsx:227-244),
 * - `chart-json` -> the native chart card, with the json code block as its fallback (:198-226),
 * - `mermaid` -> the diagram once the fence is complete, the plain fence while it streams
 *   (EnrichedMarkdownText.tsx:71-75),
 * - anything else -> the code block, coloured for the languages RN colours (codeBlockMarkdown.ts).
 * A fence is final when it closed or the message stopped streaming (liveVisualBlocks.ts:158-166).
 */
@Composable
fun RichFenceBlock(
    fence: RichBlock.Fence,
    streaming: Boolean,
    modifier: Modifier = Modifier,
    visualScopeId: String? = null,
) {
    val isFinal = fence.closed || !streaming
    when (fence.language) {
        "live-html" -> {
            val meta = parseLiveVisualFenceMeta(fence.meta)
            val offset = fence.sourceOffset
            LiveVisualCard(
                id = if (visualScopeId != null) "$visualScopeId:live-html:$offset" else "live-html:$offset",
                html = fence.code,
                isFinal = isFinal,
                modifier = modifier,
                mode = meta.mode,
                compact = meta.compact,
                title = meta.title,
                onRequestFix = LocalRichContentScope.current?.onRequestVisualFix,
            )
        }
        "chart-json" -> NativeChartCard(
            rawJson = fence.code,
            isFinal = isFinal,
            modifier = modifier,
            title = parseLiveVisualFenceMeta(fence.meta).title,
            renderFallback = { code -> HighlightedCodeBlock(code = code, language = "json") },
        )
        "mermaid" -> if (isFinal) {
            MermaidCodeBlock(code = fence.code, modifier = modifier)
        } else {
            HighlightedCodeBlock(code = fence.code, language = "mermaid", modifier = modifier, isFinal = false)
        }
        else -> HighlightedCodeBlock(
            code = fence.code,
            language = fence.language.ifEmpty { null },
            modifier = modifier,
            isFinal = isFinal,
        )
    }
}

/**
 * The thread feed's entry point (lane A3 hook): a fenced block from the feed's own Markdown parser, given
 * its info string (`MarkdownBlock.CodeBlock.language`) and code. Use [RichFenceBlock] directly when the
 * parser knows whether the fence closed.
 */
@Composable
fun RichFeedFence(info: String?, code: String, streaming: Boolean, modifier: Modifier = Modifier, sourceOffset: Int = 0) {
    RichFenceBlock(
        fence = RichBlock.Fence(info = info.orEmpty(), code = code, closed = !streaming, sourceOffset = sourceOffset),
        streaming = streaming,
        modifier = modifier,
    )
}
