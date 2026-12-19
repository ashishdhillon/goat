package si.goat.mobile.core

import si.goat.mobile.BuildConfig

/**
 * Pen relay channel selection derived from explicit build configuration (`GOAT_PEN_CHANNEL`),
 * unified with M2-A `GoatPenChannelResolver` semantics so `si.goat.goat2.native` (preview) always
 * targets [RELEASE] production relays and `si.goat.goat2.native.dev` targets [DEV].
 */
enum class PenChannel(val wireName: String) {
    DEV("dev"),
    RELEASE("release"),
    ;

    /**
     * Compiled default Pen relay origins matching `packages/pen-protocol/src/client/pairing.ts`
     * `DEFAULT_PEN_RELAYS`. Used when a pairing QR or persisted host record omits explicit relays
     * or for relay allowlist validation before Rust `PenPairingService.compiledRelays()` is queried.
     */
    fun compiledDefaultRelays(): List<String> = when (this) {
        RELEASE -> DEFAULT_RELEASE_RELAYS
        DEV -> DEFAULT_DEV_RELAYS
    }

    companion object {
        val DEFAULT_RELEASE_RELAYS: List<String> = listOf(
            "wss://158-180-76-7.sslip.io",
            "wss://goat2-pen-relay.pos090001.workers.dev",
            "wss://pen-relay.pos090001.workers.dev",
        )

        val DEFAULT_DEV_RELAYS: List<String> = listOf(
            "wss://158-180-76-7.sslip.io",
            "wss://goat2-pen-relay.pos090001.workers.dev",
            "wss://pen-relay.pos090001.workers.dev",
        )

        fun fromWireName(raw: String): PenChannel =
            when (raw.trim().lowercase()) {
                "dev" -> DEV
                "release" -> RELEASE
                else -> throw IllegalArgumentException(
                    "Unsupported GOAT_PEN_CHANNEL value: '$raw'. Expected 'dev' or 'release'.",
                )
            }

        fun fromBuildConfig(raw: String = BuildConfig.GOAT_PEN_CHANNEL): PenChannel =
            fromWireName(raw)
    }
}
