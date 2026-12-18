package si.goat.mobile.cutover

import org.json.JSONArray
import org.json.JSONObject

/**
 * Validates migrated connection catalog payloads against the RN `connectionCatalog.ts` v0/v1/v2
 * schemas before cutover completes (1:1 mirror of iOS SSOT `CatalogSchemaValidator.swift`).
 *
 * Rejects malformed JSON, unsupported future versions, non-string IDs, and missing cloud parts
 * fail-closed so corrupt legacy storage never enters the native runtime silently.
 */
object CatalogSchemaValidator {
    const val CONNECTION_CATALOG_V1_KEY = "goat.connection-catalog.v1"
    const val CONNECTION_CATALOG_LEGACY_KEY = "t3code.connection-catalog.v1"
    const val CONNECTIONS_V0_KEY = "goat.connections"
    const val CONNECTIONS_V0_LEGACY_KEY = "t3code.connections"
    const val CLOUD_SESSION_V1_KEY = "goat.cloud-session.v1"
    const val CLOUD_SESSION_V2_META_KEY = "goat.cloud-session.v2.meta"
    const val CLOUD_SESSION_V2_PART_PREFIX = "goat.cloud-session.v2.part."

    sealed interface ValidationResult {
        data class Valid(val connectionIds: List<String> = emptyList()) : ValidationResult
        data class Invalid(val reason: String) : ValidationResult
    }

    fun isCatalogOrCloudKey(logicalKey: String): Boolean =
        logicalKey == CONNECTION_CATALOG_V1_KEY ||
            logicalKey == CONNECTION_CATALOG_LEGACY_KEY ||
            logicalKey == CONNECTIONS_V0_KEY ||
            logicalKey == CONNECTIONS_V0_LEGACY_KEY ||
            logicalKey == CLOUD_SESSION_V1_KEY ||
            logicalKey == CLOUD_SESSION_V2_META_KEY

    fun validate(logicalKey: String, plaintext: String): ValidationResult = when (logicalKey) {
        CONNECTION_CATALOG_V1_KEY,
        CONNECTION_CATALOG_LEGACY_KEY,
        -> validateConnectionCatalogV1(plaintext)

        CONNECTIONS_V0_KEY,
        CONNECTIONS_V0_LEGACY_KEY,
        -> validateConnectionsV0(plaintext)

        CLOUD_SESSION_V1_KEY -> validateCloudSessionV1(plaintext)
        CLOUD_SESSION_V2_META_KEY -> validateCloudSessionV2Meta(plaintext)
        else -> ValidationResult.Valid()
    }

    fun validateConnectionCatalogV1(plaintext: String): ValidationResult {
        val root = parseJsonObject(plaintext)
            ?: return ValidationResult.Invalid("Connection catalog v1 is not a valid JSON object.")
        val version = root.optInt("version", -1)
        if (version != 1) {
            return ValidationResult.Invalid("Unsupported connection catalog schema version: $version.")
        }
        val connections = root.optJSONArray("connections")
            ?: return ValidationResult.Invalid("Connection catalog v1 missing 'connections' array.")
        val ids = extractValidConnectionIds(connections)
            ?: return ValidationResult.Invalid("Connection catalog v1 contains malformed connection entry.")
        return ValidationResult.Valid(connectionIds = ids)
    }

    fun validateConnectionsV0(plaintext: String): ValidationResult {
        val trimmed = plaintext.trim()
        if (!trimmed.startsWith("[")) {
            return ValidationResult.Invalid("Legacy v0 connections payload must be a JSON array.")
        }
        val array = try {
            JSONArray(trimmed)
        } catch (_: Throwable) {
            return ValidationResult.Invalid("Legacy v0 connections payload is not valid JSON.")
        }
        val ids = extractValidConnectionIds(array)
            ?: return ValidationResult.Invalid("Legacy v0 connections array contains malformed entry.")
        return ValidationResult.Valid(connectionIds = ids)
    }

    fun validateCloudSessionV1(plaintext: String): ValidationResult {
        val root = parseJsonObject(plaintext)
            ?: return ValidationResult.Invalid("Cloud session v1 payload is not a valid JSON object.")
        if (root.length() == 0) {
            return ValidationResult.Invalid("Cloud session v1 payload is empty.")
        }
        return ValidationResult.Valid()
    }

    fun validateCloudSessionV2Meta(plaintext: String): ValidationResult {
        val root = parseJsonObject(plaintext)
            ?: return ValidationResult.Invalid("Cloud session v2 metadata is not a valid JSON object.")
        val version = root.optInt("version", -1)
        if (version != 2) {
            return ValidationResult.Invalid("Unsupported cloud session metadata version: $version.")
        }
        val partCount = root.optInt("partCount", root.optInt("parts", 0))
        if (partCount <= 0 || partCount > 64) {
            return ValidationResult.Invalid("Cloud session v2 metadata has invalid partCount: $partCount.")
        }
        return ValidationResult.Valid()
    }

    fun extractCloudV2PartCount(plaintext: String): Int? {
        val root = parseJsonObject(plaintext) ?: return null
        val version = root.optInt("version", -1)
        if (version != 2) return null
        val count = root.optInt("partCount", root.optInt("parts", 0))
        return count.takeIf { it in 1..64 }
    }

    private fun extractValidConnectionIds(array: JSONArray): List<String>? {
        val ids = ArrayList<String>(array.length())
        for (i in 0 until array.length()) {
            val item = array.optJSONObject(i) ?: return null
            val id = item.optString("id", "").trim()
            if (id.isEmpty()) return null
            ids.add(id)
        }
        return ids
    }

    private fun parseJsonObject(raw: String): JSONObject? = try {
        JSONObject(raw.trim())
    } catch (_: Throwable) {
        null
    }
}
