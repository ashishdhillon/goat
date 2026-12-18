package si.goat.mobile.cutover

import org.json.JSONArray
import org.json.JSONObject

/**
 * Validates migrated connection catalog and cloud session metadata payloads against the real RN
 * `connectionCatalog.ts` / `storageDocument.ts` / `cloud.ts` contracts (1:1 mirror of iOS SSOT
 * `CatalogSchemaValidator.swift`).
 *
 * - `goat.connection-catalog.v1` / `t3code.connection-catalog.v1`: validates RN
 *   `ConnectionCatalogStorageDocument` (`schemaVersion == 1` with `targets`, `profiles`,
 *   `credentials`, `remoteDpopTokens` arrays), plus legacy minimal `{"version":1}` payloads while
 *   failing closed on future/unsupported versions (`schemaVersion != 1` or `version >= 2`).
 * - `goat.connections` / `t3code.connections`: validates legacy v0 JSON array of non-blank host
 *   strings or objects containing `environmentId` / `id`.
 * - `goat.mobile.cloud.meta.v1`: validates RN cloud session chunk metadata (`v == 2`, `slot in 0..1`,
 *   `parts in 1..32`).
 */
object CatalogSchemaValidator {
    const val CONNECTION_CATALOG_V1_KEY = "goat.connection-catalog.v1"
    const val CONNECTION_CATALOG_LEGACY_KEY = "t3code.connection-catalog.v1"
    const val CONNECTIONS_V0_KEY = "goat.connections"
    const val CONNECTIONS_V0_LEGACY_KEY = "t3code.connections"
    const val CLOUD_META_V1_KEY = "goat.mobile.cloud.meta.v1"
    const val CLOUD_META_V1_LEGACY_KEY = "t3code.mobile.cloud.meta.v1"

    sealed interface ValidationResult {
        data class Valid(val environmentIds: List<String> = emptyList()) : ValidationResult
        data class Invalid(val reason: String) : ValidationResult
    }

    fun isCatalogOrCloudKey(logicalKey: String): Boolean =
        logicalKey == CONNECTION_CATALOG_V1_KEY ||
            logicalKey == CONNECTION_CATALOG_LEGACY_KEY ||
            logicalKey == CONNECTIONS_V0_KEY ||
            logicalKey == CONNECTIONS_V0_LEGACY_KEY ||
            logicalKey == CLOUD_META_V1_KEY ||
            logicalKey == CLOUD_META_V1_LEGACY_KEY

    fun validate(logicalKey: String, plaintext: String): ValidationResult = when (logicalKey) {
        CONNECTION_CATALOG_V1_KEY,
        CONNECTION_CATALOG_LEGACY_KEY,
        -> validateConnectionCatalogV1(plaintext)

        CONNECTIONS_V0_KEY,
        CONNECTIONS_V0_LEGACY_KEY,
        -> validateConnectionsV0(plaintext)

        CLOUD_META_V1_KEY,
        CLOUD_META_V1_LEGACY_KEY,
        -> validateCloudMetaV1(plaintext)

        else -> ValidationResult.Valid()
    }

    fun validateConnectionCatalogV1(plaintext: String): ValidationResult {
        val root = parseJsonObject(plaintext)
            ?: return ValidationResult.Invalid("Connection catalog v1 is not a valid JSON object.")

        if (root.has("schemaVersion")) {
            val schemaVersion = exactInt(root, "schemaVersion")
            if (schemaVersion != 1) {
                return ValidationResult.Invalid("Unsupported connection catalog schemaVersion: $schemaVersion.")
            }
            val requiredArrays = listOf("targets", "profiles", "credentials", "remoteDpopTokens")
            for (field in requiredArrays) {
                if (root.optJSONArray(field) == null) {
                    return ValidationResult.Invalid("Connection catalog v1 missing required '$field' array.")
                }
            }
            val envIds = linkedSetOf<String>()
            root.optJSONObject("hub")?.optString("environmentId", "")?.trim()
                ?.takeIf { it.isNotEmpty() }?.let(envIds::add)
            for (field in listOf("targets", "profiles", "remoteDpopTokens")) {
                val arr = root.optJSONArray(field) ?: continue
                for (i in 0 until arr.length()) {
                    val item = arr.optJSONObject(i)
                        ?: return ValidationResult.Invalid("Connection catalog '$field' contains non-object entry.")
                    val envId = item.optString("environmentId", "").trim()
                    if (envId.isEmpty()) {
                        return ValidationResult.Invalid("Connection catalog '$field' entry missing environmentId.")
                    }
                    envIds.add(envId)
                }
            }
            return ValidationResult.Valid(environmentIds = envIds.toList())
        }

        // Legacy minimal v1 envelope (`{"version": 1, ...}`): reject future versions or malformed arrays.
        if (root.has("version")) {
            val version = exactInt(root, "version")
            if (version != 1) {
                return ValidationResult.Invalid("Unsupported connection catalog version: $version.")
            }
            if (root.has("connections")) {
                val connections = root.optJSONArray("connections")
                    ?: return ValidationResult.Invalid("Connection catalog 'connections' field must be an array.")
                val ids = extractLegacyConnectionIds(connections)
                    ?: return ValidationResult.Invalid("Connection catalog contains malformed entry.")
                return ValidationResult.Valid(environmentIds = ids)
            }
            return ValidationResult.Valid()
        }

        return ValidationResult.Invalid("Connection catalog missing schemaVersion == 1.")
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
        val ids = extractLegacyConnectionIds(array)
            ?: return ValidationResult.Invalid("Legacy v0 connections array contains malformed entry.")
        return ValidationResult.Valid(environmentIds = ids)
    }

    fun validateCloudMetaV1(plaintext: String): ValidationResult {
        val root = parseJsonObject(plaintext)
            ?: return ValidationResult.Invalid("Cloud metadata v1 is not a valid JSON object.")
        val v = exactInt(root, "v")
        if (v != 2) {
            return ValidationResult.Invalid("Unsupported cloud metadata version v=$v (expected 2).")
        }
        val slot = exactInt(root, "slot")
        if (slot != 0 && slot != 1) {
            return ValidationResult.Invalid("Cloud metadata slot=$slot out of range (expected 0 or 1).")
        }
        val parts = exactInt(root, "parts")
        if (parts == null || parts !in 1..32) {
            return ValidationResult.Invalid("Cloud metadata parts=$parts out of range (expected 1..32).")
        }
        return ValidationResult.Valid()
    }

    private fun extractLegacyConnectionIds(array: JSONArray): List<String>? {
        val ids = ArrayList<String>(array.length())
        for (i in 0 until array.length()) {
            val raw = array.opt(i) ?: return null
            when (raw) {
                is String -> {
                    val trimmed = raw.trim()
                    if (trimmed.isEmpty()) return null
                    ids.add(trimmed)
                }
                is JSONObject -> {
                    val id = raw.optString("environmentId", "").trim()
                        .ifEmpty { raw.optString("id", "").trim() }
                    if (id.isEmpty()) return null
                    ids.add(id)
                }
                else -> return null
            }
        }
        return ids
    }

    private fun exactInt(obj: JSONObject, key: String): Int? {
        if (!obj.has(key) || obj.isNull(key)) return null
        val value = obj.opt(key)
        return when (value) {
            is Int -> value
            is Long -> value.toInt().takeIf { it.toLong() == value }
            else -> null
        }
    }

    private fun parseJsonObject(raw: String): JSONObject? = try {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("{")) null else JSONObject(trimmed)
    } catch (_: Throwable) {
        null
    }
}
