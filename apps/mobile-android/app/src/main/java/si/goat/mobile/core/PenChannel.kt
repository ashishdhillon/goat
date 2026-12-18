package si.goat.mobile.core

import si.goat.mobile.BuildConfig

/**
 * Pen relay channel selection unified with `GoatPenChannelResolver` (`native/android/libs/goat-pen-core`).
 *
 * Precedence:
 * 1. Explicit `GOAT_PEN_CHANNEL` build config (`"dev"` / `"release"`, case-insensitive).
 * 2. Package name suffix `.dev` (covers both `si.goat.goat2.mobile.dev` and `si.goat.goat2.native.dev`),
 *    avoiding the legacy trap where `si.goat.goat2.native` was misclassified.
 */
enum class PenChannel(val wireName: String) {
    DEV("dev"),
    RELEASE("release"),
    ;

    companion object {
        fun fromBuildConfig(
            raw: String = BuildConfig.GOAT_PEN_CHANNEL,
            applicationId: String = BuildConfig.APPLICATION_ID,
        ): PenChannel {
            val normalized = raw.trim().lowercase()
            if (normalized.isEmpty()) {
                return resolve(packageName = applicationId, explicitChannel = null)
            }
            return when (normalized) {
                "dev" -> DEV
                "release" -> RELEASE
                else -> throw IllegalArgumentException(
                    "Unsupported GOAT_PEN_CHANNEL value: '$raw'. Expected 'dev' or 'release'.",
                )
            }
        }

        /**
         * Matches `si.goat.mobile.pen.GoatPenChannelResolver.isDevChannel` 1:1.
         */
        fun resolve(packageName: String, explicitChannel: String? = null): PenChannel {
            when (explicitChannel?.trim()?.lowercase()) {
                "dev" -> return DEV
                "release" -> return RELEASE
            }
            val trimmedPackage = packageName.trim()
            return if (
                trimmedPackage.endsWith(".dev") ||
                trimmedPackage.startsWith("si.goat.goat2.mobile.dev")
            ) {
                DEV
            } else {
                RELEASE
            }
        }
    }
}
