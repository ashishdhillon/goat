package si.goat.mobile.core

/**
 * Canonical host-scoped thread identifier pairing an environment/machine ID with a thread ID.
 *
 * 1:1 mirror of iOS SSOT `HostScopedThreadID` so identical thread IDs on two paired hosts never
 * collide in navigation, drafts, or streaming state.
 */
data class HostScopedThreadId(
    val machineId: String,
    val threadId: String,
) {
    val trimmedMachineId: String
        get() = machineId.trim()

    val trimmedThreadId: String
        get() = threadId.trim()

    val canonicalKey: String
        get() = if (trimmedMachineId.isEmpty()) {
            trimmedThreadId
        } else {
            "$trimmedMachineId$SEPARATOR$trimmedThreadId"
        }

    companion object {
        const val SEPARATOR: String = "::"

        fun of(machineId: String?, threadId: String): HostScopedThreadId =
            HostScopedThreadId(
                machineId = machineId.orEmpty().trim(),
                threadId = threadId.trim(),
            )

        fun parse(rawKey: String, fallbackMachineId: String = ""): HostScopedThreadId {
            val trimmed = rawKey.trim()
            val idx = trimmed.indexOf(SEPARATOR)
            return if (idx >= 0) {
                HostScopedThreadId(
                    machineId = trimmed.substring(0, idx).trim(),
                    threadId = trimmed.substring(idx + SEPARATOR.length).trim(),
                )
            } else {
                HostScopedThreadId(
                    machineId = fallbackMachineId.trim(),
                    threadId = trimmed,
                )
            }
        }
    }
}
