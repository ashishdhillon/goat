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
 *
 * Security invariants:
 * - Rejects embedded credentials (`user:pass@`), control characters (`\r`, `\n`, `\`, `\0`) both
 *   before and after URL decoding, and non-http(s) nested `url=` / `pairingUrl=` targets
 *   (preventing `file://`, `javascript:`, or public `http://` scheme smuggling).
 * - Supports `?pen=`, `#token=`, `?token=`, `?code=`, `?url=`, `?pairingUrl=`, and all current +
 *   legacy `-dev`/`-preview` schemes (`goat2*`, `goat*`, `t3code*`).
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
        "goat-dev",
        "goat-preview",
        "t3code",
        "t3code-dev",
        "t3code-preview",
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
        if (trimmed.isEmpty() || containsForbiddenControlChars(trimmed)) return false
        if (extractPairingUrlFromQrPayload(trimmed) != null) return true
        val uri = parseSafeUri(trimmed) ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme in pairingLinkSchemes) return true
        if (scheme == "http" || scheme == "https") {
            val query = parseQueryParams(uri.rawQuery)
            val hash = parseQueryParams(uri.rawFragment)
            return query.containsKey("code") ||
                query.containsKey("pair") ||
                query.containsKey("token") ||
                query.containsKey("pen") ||
                query.containsKey(MOBILE_PAIRING_URL_PARAM) ||
                hash.containsKey("token") ||
                uri.path.orEmpty().lowercase().contains("/pair")
        }
        return false
    }

    fun extractPairingUrlFromQrPayload(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || containsForbiddenControlChars(trimmed)) return null
        val uri = parseSafeUri(trimmed) ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        val params = parseQueryParams(uri.rawQuery)
        params[MOBILE_PAIRING_URL_PARAM]?.trim()?.takeIf { it.isNotEmpty() }?.let { embedded ->
            return embedded
        }
        if (scheme in pairingLinkSchemes && uri.host?.lowercase() == "pair") {
            params["url"]?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
            return trimmed
        }
        return null
    }

    fun parsePairingInput(raw: String): PairingParseResult =
        parsePairingInputInternal(raw, remainingUnwrapDepth = 1)

    private fun parsePairingInputInternal(raw: String, remainingUnwrapDepth: Int): PairingParseResult {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            return PairingParseResult.Invalid("Enter a GOAT 2 pairing URL, QR payload, or pairing code.")
        }
        if (containsForbiddenControlChars(trimmed)) {
            return PairingParseResult.Invalid("Pairing payload contains unsupported control characters.")
        }

        val uri = parseSafeUri(trimmed)
        if (uri != null && !uri.scheme.isNullOrBlank()) {
            return parseUri(uri, trimmed, remainingUnwrapDepth)
        }

        if (manualCodeRegex.matches(trimmed)) {
            return PairingParseResult.Valid(
                ParsedPairingLink(
                    hostUrl = "",
                    code = trimmed,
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

    private fun parseUri(uri: URI, raw: String, remainingUnwrapDepth: Int): PairingParseResult {
        val scheme = uri.scheme?.lowercase().orEmpty()
        if (uri.rawUserInfo != null) {
            return PairingParseResult.Invalid("Pairing URLs must not contain embedded user credentials.")
        }
        val params = parseQueryParams(uri.rawQuery)
        val hashParams = parseQueryParams(uri.rawFragment)

        if (scheme in pairingLinkSchemes) {
            val host = uri.host?.lowercase().orEmpty()
            if (host != "pair") {
                return PairingParseResult.Invalid("Unsupported $scheme:// pairing link format (expected $scheme://pair).")
            }
            val nestedTarget = params[MOBILE_PAIRING_URL_PARAM]?.trim()?.takeIf { it.isNotEmpty() }
                ?: params["url"]?.trim()?.takeIf { it.isNotEmpty() }
            if (nestedTarget != null) {
                if (remainingUnwrapDepth <= 0) {
                    return PairingParseResult.Invalid("Nested pairing URL depth exceeded.")
                }
                if (containsForbiddenControlChars(nestedTarget)) {
                    return PairingParseResult.Invalid("Embedded pairing URL contains forbidden characters.")
                }
                val nestedUri = parseSafeUri(nestedTarget)
                    ?: return PairingParseResult.Invalid("Embedded pairing URL is malformed.")
                val nestedScheme = nestedUri.scheme?.lowercase().orEmpty()
                if (nestedScheme != "http" && nestedScheme != "https") {
                    return PairingParseResult.Invalid("Embedded pairing URL must use http:// or https://.")
                }
                return parseHttpUri(nestedUri, nestedTarget)
            }

            val code = params["code"]?.trim()?.takeIf { it.isNotEmpty() }
            val token = hashParams["token"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: params["token"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: params["pen"]?.trim()?.takeIf { it.isNotEmpty() }
            val label = params["label"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: params["name"]?.trim()?.takeIf { it.isNotEmpty() }
            if (code == null && token == null) {
                return PairingParseResult.Invalid("Pairing link is missing a host URL, pen token, or pairing code.")
            }
            return PairingParseResult.Valid(
                ParsedPairingLink(
                    hostUrl = raw,
                    code = code,
                    token = token,
                    label = label,
                    isLanOrIp = false,
                ),
            )
        }

        if (scheme == "http" || scheme == "https") {
            return parseHttpUri(uri, raw)
        }

        return PairingParseResult.Invalid("Unsupported URL scheme '$scheme' for pairing.")
    }

    private fun parseHttpUri(uri: URI, raw: String): PairingParseResult {
        val scheme = uri.scheme?.lowercase().orEmpty()
        if (uri.rawUserInfo != null) {
            return PairingParseResult.Invalid("Pairing URLs must not contain embedded user credentials.")
        }
        val host = uri.host?.trim().orEmpty()
        if (host.isEmpty()) {
            return PairingParseResult.Invalid("Pairing URL is missing a hostname.")
        }
        val lanOrIp = isIpLiteral(host) || host.equals("localhost", ignoreCase = true) || host.endsWith(".local")
        if (scheme == "http" && !lanOrIp && !host.endsWith(".ts.net")) {
            return PairingParseResult.Invalid("Public pairing hosts must use https:// (http:// is allowed only on LAN/Tailnet).")
        }
        val params = parseQueryParams(uri.rawQuery)
        val hashParams = parseQueryParams(uri.rawFragment)
        return PairingParseResult.Valid(
            ParsedPairingLink(
                hostUrl = raw,
                code = params["code"]?.trim()?.takeIf { it.isNotEmpty() },
                token = hashParams["token"]?.trim()?.takeIf { it.isNotEmpty() }
                    ?: params["token"]?.trim()?.takeIf { it.isNotEmpty() }
                    ?: params["pen"]?.trim()?.takeIf { it.isNotEmpty() },
                label = params["label"]?.trim()?.takeIf { it.isNotEmpty() },
                isLanOrIp = lanOrIp,
            ),
        )
    }

    private fun containsForbiddenControlChars(value: String): Boolean =
        value.any { it == '\n' || it == '\r' || it == '\\' || it == '\u0000' }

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
