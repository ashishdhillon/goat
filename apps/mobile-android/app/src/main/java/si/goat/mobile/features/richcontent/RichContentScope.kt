package si.goat.mobile.features.richcontent

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import si.goat.mobile.core.GoatRichContentHost

/**
 * Where rich feed content reads from: the host, the machine and thread of the feed, and the RN
 * `onRequestVisualFix` callback (AssistantMarkdownBlocks.tsx:131). The thread screen (lane A3) provides
 * it once around its feed with [ProvideRichContent]; renderers that need the host read it from here.
 */
data class RichContentScope(
    val host: GoatRichContentHost,
    val environmentId: String,
    val threadId: String?,
    /** RN `environmentLabel` of the machine, shown as the artifact viewer subtitle (TurnArtifactChip.tsx:20). */
    val machineLabel: String,
    /** RN sends the error back as a follow-up asking the agent to fix the visual; null hides Fix. */
    val onRequestVisualFix: ((String) -> Unit)? = null,
)

/** Null outside a feed: renderers that need the host then show their offline form. */
val LocalRichContentScope = staticCompositionLocalOf<RichContentScope?> { null }

@Composable
fun ProvideRichContent(scope: RichContentScope, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalRichContentScope provides scope, content = content)
}
