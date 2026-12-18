package si.goat.mobile.ui.workspace

import java.net.URI

/**
 * Canonical route registry for all 4 M4-A developer surfaces (1:1 mirror of iOS SSOT
 * `M4ARouteRegistry.swift`): Diff Viewer, Files Browser, Terminal, and Pull Requests.
 */
enum class M4ARoute(
    val slug: String,
    val title: String,
    val subtitle: String,
) {
    DIFF("diff", "Diff Viewer", "Working tree, branch diff, hunk review & PR comments"),
    FILES("files", "Files Browser", "Repository tree, file preview & instant search"),
    TERMINAL("terminal", "Terminal", "Interactive host shell sessions & scrollback"),
    PULL_REQUESTS("prs", "Pull Requests", "Open PRs, checks, review threads & watch controls"),
    ;

    val canonicalPath: String
        get() = "/m4a/$slug"
}

object M4ARouteRegistry {
    val allRoutes: List<M4ARoute> = M4ARoute.entries

    private val allowedSchemes = setOf(
        "goat2",
        "goat2-dev",
        "goat2-preview",
        "goat2-native",
        "goat2-native-dev",
    )

    fun resolve(uriOrPath: String): M4ARoute? {
        val trimmed = uriOrPath.trim()
        if (trimmed.isEmpty() ||
            trimmed.contains('%') ||
            trimmed.contains('\\') ||
            trimmed.contains("..") ||
            trimmed.contains('?') ||
            trimmed.contains('#') ||
            !trimmed.all { it.code in 0x21..0x7E }
        ) {
            return null
        }
        if (trimmed.startsWith("/m4a/")) {
            val parts = trimmed.split('/').filter { it.isNotEmpty() }
            if (parts.size != 2 || parts[0] != "m4a") return null
            return routeForSlug(parts[1].lowercase())
        }
        val uri = try {
            URI(trimmed)
        } catch (_: Exception) {
            return null
        }
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme !in allowedSchemes) return null
        if (uri.rawUserInfo != null || uri.port != -1 || uri.rawQuery != null || uri.rawFragment != null) {
            return null
        }
        val rawPath = uri.rawPath.orEmpty()
        if (rawPath.isNotEmpty() && rawPath != "/") return null
        val host = uri.host?.lowercase() ?: return null
        return routeForSlug(host)
    }

    private fun routeForSlug(slug: String): M4ARoute? = when (slug) {
        "diff", "diff-viewer", "review" -> M4ARoute.DIFF
        "files", "files-browser", "explorer" -> M4ARoute.FILES
        "terminal", "shell" -> M4ARoute.TERMINAL
        "prs", "pull-requests", "pr" -> M4ARoute.PULL_REQUESTS
        else -> null
    }
}
