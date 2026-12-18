package si.goat.mobile.core

/**
 * Lock-free atomic FFI boundary counters projected from Rust `goat2-client-ffi`
 * (`FfiBoundaryMetrics` in M1-INT #6467). 1:1 mirror of iOS SSOT `FfiBoundaryMetricsSnapshot`.
 */
data class FfiBoundaryMetricsSnapshot(
    val rustInternalEventsTotal: Long = 0L,
    val ffiCallsTotal: Long = 0L,
    val ffiBytesOutTotal: Long = 0L,
    val wakeSignalsTotal: Long = 0L,
    val coalescedBatchesTotal: Long = 0L,
    val offscreenSuppressedEventsTotal: Long = 0L,
)

/**
 * Provides live Rust Megazord FFI boundary telemetry to Diagnostics (`M4-C`).
 */
interface FfiMetricsProvider {
    fun currentFfiMetrics(): FfiBoundaryMetricsSnapshot?
}

sealed interface NativeClientSurface {
    data object Workspace : NativeClientSurface
    data class Thread(val environmentId: String, val threadId: String) : NativeClientSurface
    data class Bot(val environmentId: String, val botId: String) : NativeClientSurface
    data class Terminal(
        val environmentId: String,
        val threadId: String,
        val sessionId: String,
    ) : NativeClientSurface
    data class Review(val environmentId: String, val threadId: String) : NativeClientSurface
    data object Background : NativeClientSurface
}

enum class NativeClientChangeKind {
    WORKSPACE_DELTA,
    THREAD_FEED_DELTA,
    MARKDOWN_SNAPSHOT,
    RPC_RESPONSE,
    SUPERVISOR_STATE,
    TERMINAL_OUTPUT,
    DIFF_UPDATED,
    FILES_UPDATED,
    PR_UPDATED,
    NOTIFICATION_UPDATED,
    UNKNOWN,
}

data class NativeClientChange(
    val kind: NativeClientChangeKind,
    val environmentId: String?,
    val threadId: String?,
    val requestId: String?,
    val payloadJson: String,
    val sequence: Long = 0L,
    val rpcOk: Boolean = true,
    val rpcErrorCode: String? = null,
    val socketId: String? = null,
    val socketConnected: Boolean? = null,
    val attachmentEpoch: Long = 0L,
)

data class NativeClientChangeBatch(
    val changes: List<NativeClientChange>,
    val hasMore: Boolean,
    val approxBytes: Long = 0L,
)

data class NativeClientRpcSpec(
    val environmentId: String,
    val method: String,
    val paramsJson: String = "{}",
    val timeoutMs: Long? = 15_000L,
)

data class NativeClientOutboundFrame(
    val environmentId: String,
    val socketId: String,
    val attachmentEpoch: Long,
    val requestId: String?,
    val clientRequestId: String?,
    val subscriptionId: String?,
    val payloadJson: String,
)

data class NativeClientQuiesceReport(
    val lifecycleGeneration: Long,
    val safeToSuspend: Boolean,
    val totalOpenConnectionsAfter: Int,
)

data class NativeClientLifecycleReport(
    val lifecycleGeneration: Long,
    val resumed: Boolean,
)

data class NativeClientRuntimeConfig(
    val conversationDbPath: String,
    val shellDbPath: String,
    val deviceId: String,
    val deviceName: String,
    val penChannel: String,
)

/**
 * Pure Kotlin abstraction over M1-INT `NativeClientHandle` (1:1 mirror of iOS SSOT `NativeClientBridge`).
 * Allows deterministic JVM unit tests without loading `.so` binaries while binding 1:1 to real
 * UniFFI `expo.modules.goatpenrs.core.NativeClientHandle` in native builds.
 */
interface NativeClientBridge {
    fun subscribeWake(onWake: () -> Unit): Long
    fun unsubscribeWake(subscriptionId: Long): Boolean
    fun drainChanges(byteBudget: Long = 65_536L): NativeClientChangeBatch
    fun setActiveSurface(surface: NativeClientSurface, nowMs: Long)
    fun sendRpcRequest(
        spec: NativeClientRpcSpec,
        socketId: String,
        attachmentEpoch: Long,
        clientRequestId: String?,
        sendViaPen: Boolean,
        nowMs: Long,
    ): NativeClientOutboundFrame
    fun canonicalMethod(method: String): String
    fun willResignActive(nowMs: Long): NativeClientLifecycleReport
    fun quiesceAndClose(deadlineMs: Long, nowMs: Long): NativeClientQuiesceReport
    fun resumeWrites(nowMs: Long): NativeClientLifecycleReport
    fun trimMemory(keepActiveSurface: Boolean)
    fun ffiMetrics(): FfiBoundaryMetricsSnapshot
    fun shutdown(nowMs: Long): NativeClientQuiesceReport
}
