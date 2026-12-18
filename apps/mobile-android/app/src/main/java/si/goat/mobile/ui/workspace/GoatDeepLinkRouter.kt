package si.goat.mobile.ui.workspace

import java.net.URI
import si.goat.mobile.core.HostScopedThreadId
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.gitwrite.M4BRouteRegistry
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.features.settings.M4CRouteRegistry
import si.goat.mobile.ui.features.pairing.PairingParser

sealed interface GoatDeepLinkDestination {
    data class Pairing(val rawUrl: String) : GoatDeepLinkDestination
    data class Thread(val scopedId: HostScopedThreadId) : GoatDeepLinkDestination
    data class Tab(val tab: WorkspaceTab) : GoatDeepLinkDestination
    data class M4A(val route: M4ARoute) : GoatDeepLinkDestination
    data class M4B(val route: M4BRoute) : GoatDeepLinkDestination
    data class M4C(val route: M4CRoute) : GoatDeepLinkDestination
}

/**
 * Fail-closed deep link router (1:1 mirror of iOS SSOT `GoatDeepLinkRouter.swift`) covering
 * pairing URLs (including legacy `goat://` and `t3code://` QR links), host-scoped threads,
 * workspace tabs, and ALL 14 M4-A / M4-B / M4-C surface routes.
 */
object GoatDeepLinkRouter {
    val primarySchemes: Set<String> = setOf(
        "goat2",
        "goat2-dev",
        "goat2-preview",
        "goat2-native",
        "goat2-native-dev",
    )

    fun resolve(rawUrl: String): GoatDeepLinkDestination? {
        val trimmed = rawUrl.trim()
        val lowered = trimmed.lowercase()
        if (trimmed.isEmpty() ||
            trimmed.contains('\\') ||
            trimmed.contains("..") ||
            trimmed.contains('\u0000') ||
            lowered.contains("%2e") ||
            lowered.contains("%5c") ||
            lowered.contains("%00")
        ) {
            return null
        }
        val uri = try {
            URI(trimmed)
        } catch (_: Throwable) {
            return null
        }
        val scheme = uri.scheme?.lowercase() ?: return null
        if (uri.rawUserInfo != null) return null
        val decodedPath = uri.path.orEmpty()
        if (decodedPath.contains("..") || decodedPath.contains('\\') || decodedPath.contains('\u0000')) {
            return null
        }

        // 1. Pairing links across both current and legacy QR schemes.
        if (scheme in PairingParser.pairingLinkSchemes) {
            val host = uri.host?.lowercase().orEmpty()
            val hasPairingParam = uri.rawQuery.orEmpty().contains("${PairingParser.MOBILE_PAIRING_URL_PARAM}=")
            if (host == "pair" || hasPairingParam) {
                return GoatDeepLinkDestination.Pairing(trimmed)
            }
        }

        if (scheme !in primarySchemes) return null

        // 2. M4-C canonical routes (`goat2://settings`, `goat2://diagnostics`, etc.).
        M4CRouteRegistry.resolve(trimmed)?.let { return GoatDeepLinkDestination.M4C(it) }

        // 3. M4-A canonical routes (`goat2://diff`, `goat2://files`, `goat2://terminal`, `goat2://prs`).
        M4ARouteRegistry.resolve(trimmed)?.let { return GoatDeepLinkDestination.M4A(it) }

        val host = uri.host?.lowercase().orEmpty()
        val pathParts = uri.rawPath.orEmpty().split('/').filter { it.isNotEmpty() }

        // 4. M4-B parity routes (`goat2://git-write`, `goat2://notes`, `goat2://memory`, etc.).
        resolveM4BSlug(host)?.let { return GoatDeepLinkDestination.M4B(it) }
        if (host == "m4b" && pathParts.isNotEmpty()) {
            resolveM4BSlug(pathParts.first().lowercase())?.let { return GoatDeepLinkDestination.M4B(it) }
        }

        // 5. Host-scoped thread deep link:
        //    - `goat2://thread/<threadId>?machineId=<machineId>`
        //    - `goat2://thread/<machineId>/<threadId>`
        if (host == "thread" || host == "threads") {
            if (pathParts.isEmpty()) return GoatDeepLinkDestination.Tab(WorkspaceTab.THREADS)
            if (pathParts.any { it == "." || it == ".." }) return null
            if (pathParts.size == 2) {
                val scoped = HostScopedThreadId(machineId = pathParts[0], threadId = pathParts[1])
                return if (scoped.trimmedThreadId.isEmpty()) null else GoatDeepLinkDestination.Thread(scoped)
            }
            if (pathParts.size == 1) {
                val machineId = extractQueryParam(uri.rawQuery, "machineId")
                    ?: extractQueryParam(uri.rawQuery, "environmentId")
                    ?: ""
                if (machineId.contains("..") || machineId.contains('\\') || machineId.contains('/')) {
                    return null
                }
                val scoped = HostScopedThreadId(machineId = machineId, threadId = pathParts[0])
                return if (scoped.trimmedThreadId.isEmpty()) null else GoatDeepLinkDestination.Thread(scoped)
            }
            return null
        }

        // 6. Workspace tabs.
        return when (host) {
            "bots" -> GoatDeepLinkDestination.Tab(WorkspaceTab.BOTS)
            "inbox" -> GoatDeepLinkDestination.Tab(WorkspaceTab.INBOX)
            "library" -> GoatDeepLinkDestination.Tab(WorkspaceTab.LIBRARY)
            else -> null
        }
    }

    private fun resolveM4BSlug(slug: String): M4BRoute? = when (slug) {
        "git-write", "git_write", "git" -> M4BRoute.GIT_WRITE
        "notes" -> M4BRoute.NOTES
        "memory" -> M4BRoute.MEMORY
        "media-studio", "media_studio", "media" -> M4BRoute.MEDIA_STUDIO
        "live-view", "live_view", "live" -> M4BRoute.LIVE_VIEW
        else -> M4BRouteRegistry.resolvePath("m4b/$slug")
    }

    private fun extractQueryParam(rawQuery: String?, name: String): String? {
        if (rawQuery.isNullOrBlank()) return null
        return rawQuery.split('&')
            .mapNotNull { entry ->
                val idx = entry.indexOf('=')
                if (idx <= 0) null else entry.substring(0, idx) to entry.substring(idx + 1)
            }
            .firstOrNull { it.first == name }
            ?.second
            ?.takeIf { it.isNotBlank() }
    }
}
