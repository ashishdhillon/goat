package si.goat.mobile.ui.features.pairing

import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets

data class ParsedPairingLink(
    val hostUrl: String,
    val code: String?,
    val token: String?,
    val label: String?,
    val isLanOrIp: Boolean,
)

sealed interface PairingParseResult {
    data class Valid(val link: ParsedPairingLink) : PairingParseResult
    data class Invalid(val reason: String) : PairingParseResult
}

/**
 * Exact Kotlin port of `apps/mobile/src/features/connection/pairing.ts:13-34` and 1:1 mirror of
 * iOS SSOT `PairingParser.swift` for pairing URLs, QR payloads, and manual codes.
 */
object PairingParser {
    const val MOBILE_PAIRING_URL_PARAM = "pairingUrl"

    val pairingLinkSchemes: Set<String> = setOf(
        "goat2",
        "goat2-dev",
        "goat2-preview",
        "goat2-native",
        "goat2-native-dev",
        "goat",
        "t3code",
    )

    private val ipv4Regex = Regex("""^\d{1,3}(\.\d{1,3}){3}$""")
    private val manualCodeRegex = Regex("""^[A-Za-z0-9][A-Za-z0-9._-]{3,127}$""")

    fun isIpLiteral(hostname: String): Boolean {
        val h = hostname.trim().removePrefix("[").removeSuffix("]")
        if (h.isEmpty()) return false
        if (h.contains(':')) {
            return h.all { it.isDigit() || it in 'a'..'f' || it in 'A'..'F' || it == ':' || it == '.' }
        }
        if (!ipv4Regex.matches(h)) return false
        return h.split('.').all { part ->
            val n = part.toIntOrNull()
            n != null && n in 0..255
        }
    }

    fun looksLikeGoat2Pairing(raw: String): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return false
        val extracted = extractPairingUrlFromQrPayload(trimmed)
        if (extracted != null) return true
        val uri = parseSafeUri(trimmed) ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme in pairingLinkSchemes) return true
        if (scheme == "http" || scheme == "https") {
            val query = parseQueryParams(uri.rawQuery)
            return query.containsKey("code") ||
                query.containsKey("pair") ||
                query.containsKey("token") ||
                query.containsKey(MOBILE_PAIRING_URL_PARAM) ||
                uri.path.orEmpty().lowercase().contains("/pair")
        }
        return false
    }

    fun extractPairingUrlFromQrPayload(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val uri = parseSafeUri(trimmed) ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        val params = parseQueryParams(uri.rawQuery)
        params[MOBILE_PAIRING_URL_PARAM]?.takeIf { it.isNotBlank() }?.let { embedded ->
            return embedded.trim()
        }
        if (scheme in pairingLinkSchemes && uri.host?.lowercase() == "pair") {
            params["url"]?.takeIf { it.isNotBlank() }?.let { return it.trim() }
            return trimmed
        }
        return null
    }

    fun parsePairingInput(raw: String): PairingParseResult {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            return PairingParseResult.Invalid("Enter a GOAT 2 pairing URL, QR payload, or pairing code.")
        }
        if (trimmed.contains('\n') || trimmed.contains('\r') || trimmed.contains('\\')) {
            return PairingParseResult.Invalid("Pairing payload contains unsupported control characters.")
        }

        // Unwrap QR wrapper if present (`goat2://pair?pairingUrl=...`).
        val candidate = extractPairingUrlFromQrPayload(trimmed) ?: trimmed
        val uri = parseSafeUri(candidate)
        if (uri != null && !uri.scheme.isNullOrBlank()) {
            return parseUri(uri, candidate)
        }

        // Manual pairing code fallback (e.g. "ABCD-1234").
        if (manualCodeRegex.matches(candidate)) {
            return PairingParseResult.Valid(
                ParsedPairingLink(
                    hostUrl = "",
                    code = candidate,
                    token = null,
                    label = null,
                    isLanOrIp = false,
                ),
            )
        }
        return PairingParseResult.Invalid(
            "Invalid pairing link. Expected a goat2://pair URL, https:// host link, or pairing code.",
        )
    }

    private fun parseUri(uri: URI, raw: String): PairingParseResult {
        val scheme = uri.scheme?.lowercase().orEmpty()
        if (uri.rawUserInfo != null) {
            return PairingParseResult.Invalid("Pairing URLs must not contain embedded user credentials.")
        }
        val params = parseQueryParams(uri.rawQuery)
        if (scheme in pairingLinkSchemes) {
            val host = uri.host?.lowercase().orEmpty()
            if (host != "pair" && !params.containsKey("url") && !params.containsKey("code") && !params.containsKey("token")) {
                return PairingParseResult.Invalid("Unsupported $scheme:// pairing link format.")
            }
            val targetUrl = params["url"]?.trim().orEmpty()
            val code = params["code"]?.trim()?.takeIf { it.isNotEmpty() }
            val token = params["token"]?.trim()?.takeIf { it.isNotEmpty() }
            val label = params["label"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: params["name"]?.trim()?.takeIf { it.isNotEmpty() }
            if (targetUrl.isEmpty() && code == null && token == null) {
                return PairingParseResult.Invalid("Pairing link is missing a host URL or pairing code.")
            }
            val targetHost = if (targetUrl.isNotEmpty()) parseSafeUri(targetUrl)?.host.orEmpty() else ""
            return PairingParseResult.Valid(
                ParsedPairingLink(
                    hostUrl = targetUrl.ifEmpty { raw },
                    code = code,
                    token = token,
                    label = label,
                    isLanOrIp = targetHost.isNotEmpty() && (isIpLiteral(targetHost) || targetHost.endsWith(".local")),
                ),
            )
        }

        if (scheme == "http" || scheme == "https") {
            val host = uri.host?.trim().orEmpty()
            if (host.isEmpty()) {
                return PairingParseResult.Invalid("Pairing URL is missing a hostname.")
            }
            val lanOrIp = isIpLiteral(host) || host.equals("localhost", ignoreCase = true) || host.endsWith(".local")
            if (scheme == "http" && !lanOrIp && !host.endsWith(".ts.net")) {
                return PairingParseResult.Invalid("Public pairing hosts must use https:// (http:// is allowed only on LAN/Tailnet).")
            }
            return PairingParseResult.Valid(
                ParsedPairingLink(
                    hostUrl = raw,
                    code = params["code"]?.trim()?.takeIf { it.isNotEmpty() },
                    token = params["token"]?.trim()?.takeIf { it.isNotEmpty() },
                    label = params["label"]?.trim()?.takeIf { it.isNotEmpty() },
                    isLanOrIp = lanOrIp,
                ),
            )
        }

        return PairingParseResult.Invalid("Unsupported URL scheme '$scheme' for pairing.")
    }

    private fun parseSafeUri(raw: String): URI? = try {
        URI(raw)
    } catch (_: Throwable) {
        null
    }

    private fun parseQueryParams(rawQuery: String?): Map<String, String> {
        if (rawQuery.isNullOrBlank()) return emptyMap()
        val result = LinkedHashMap<String, String>()
        rawQuery.split('&').forEach { part ->
            if (part.isEmpty()) return@forEach
            val eq = part.indexOf('=')
            val key = if (eq >= 0) part.substring(0, eq) else part
            val value = if (eq >= 0) part.substring(eq + 1) else ""
            val decodedKey = decodeUrlComponent(key)
            val decodedValue = decodeUrlComponent(value)
            if (decodedKey.isNotEmpty()) {
                result[decodedKey] = decodedValue
            }
        }
        return result
    }

    private fun decodeUrlComponent(raw: String): String = try {
        URLDecoder.decode(raw, StandardCharsets.UTF_8.name())
    } catch (_: Throwable) {
        raw
    }
}
