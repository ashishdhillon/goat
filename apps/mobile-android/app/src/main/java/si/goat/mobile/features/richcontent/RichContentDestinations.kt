package si.goat.mobile.features.richcontent

import si.goat.mobile.core.GoatRichContentHost
import si.goat.mobile.features.artifacts.ArtifactViewerScreen
import si.goat.mobile.features.mcpapp.McpAppFullscreenScreen
import si.goat.mobile.features.richcontent.media.AttachmentFileScreen
import si.goat.mobile.navigation.GoatDestinationRegistry
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.GoatRouteName

/**
 * Lane A12's screens behind RN routes: `ArtifactViewer` (Stack.tsx:667-674, a card with its own app bar on
 * Android), `ThreadAttachment` (Stack.tsx:972-976) and `ThreadMcpApp` (Stack.tsx:963-971, a full-screen
 * modal). Called with one line from `registerWorkspaceDestinations`.
 */
internal fun GoatDestinationRegistry.registerRichContentDestinations(host: GoatRichContentHost) {
    register(GoatRouteName.ArtifactViewer) { route -> ArtifactViewerScreen(route as GoatRoute.ArtifactViewer, host) }
    register(GoatRouteName.ThreadAttachment) { route -> AttachmentFileScreen(route as GoatRoute.ThreadAttachment, host) }
    register(GoatRouteName.ThreadMcpApp) { route -> McpAppFullscreenScreen(route as GoatRoute.ThreadMcpApp, host) }
}
