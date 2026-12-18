package si.goat.mobile.core

import java.lang.reflect.Method
import java.lang.reflect.Proxy

/**
 * Real UniFFI JNA adapter over `expo.modules.goatpenrs.core.NativeClientHandle` generated from
 * `crates/goat2-client-ffi` (`M1-INT` #6467).
 *
 * Matches Kotlin `@JvmInline value class ULong`/`UInt` JVM mangled method and getter names
 * (`name == target || name.startsWith("$target-")`), builds `FfiNativeClientConfig` via
 * `Goat_client_coreKt.defaultNativeClientConfig(...)`, listens for `onNativeChangesAvailable`,
 * and reads exact Rust record fields (`approxBytes`, `totalOpenConnectionsAfter`, `ok`,
 * `resultJson`, `errorCode`, `text`, `revision`, `connected`, `socketId`, `attachmentEpoch`).
 */
class UniFFINativeClientBridge private constructor(
    private val handle: Any,
    private val handleClass: Class<*>,
    private val packagePrefix: String = UNIFFI_PACKAGE,
) : NativeClientBridge {

    override fun subscribeWake(onWake: () -> Unit): Long {
        val listenerInterface = Class.forName("$packagePrefix.NativeClientWakeListener")
        val proxy = Proxy.newProxyInstance(
            listenerInterface.classLoader,
            arrayOf(listenerInterface),
        ) { _, method, _ ->
            if (method.name == "onNativeChangesAvailable" ||
                method.name.startsWith("onNativeChangesAvailable-")
            ) {
                onWake()
            }
            Unit
        }
        val method = findKotlinMethod(handleClass, "subscribeWake", paramCount = 1)
        return toLong(method.invoke(handle, proxy))
    }

    override fun unsubscribeWake(subscriptionId: Long): Boolean {
        val method = findKotlinMethod(handleClass, "unsubscribeWake", paramCount = 1)
        val result = method.invoke(handle, toULongArg(method.parameterTypes[0], subscriptionId))
        return (result as? Boolean) ?: false
    }

    override fun drainChanges(byteBudget: Long): NativeClientChangeBatch {
        val method = findKotlinMethod(handleClass, "drainChanges", paramCount = 1)
        val raw = method.invoke(handle, toULongArg(method.parameterTypes[0], byteBudget))
            ?: return NativeClientChangeBatch(emptyList(), hasMore = false)
        val rawClass = raw.javaClass
        val hasMore = readKotlinProperty(raw, rawClass, "hasMore") as? Boolean ?: false
        val approxBytes = toLong(readKotlinProperty(raw, rawClass, "approxBytes"))
        val rawChanges = readKotlinProperty(raw, rawClass, "changes") as? List<*> ?: emptyList<Any?>()
        val parsed = rawChanges.mapNotNull { item -> item?.let(::parseChangeItem) }
        return NativeClientChangeBatch(changes = parsed, hasMore = hasMore, approxBytes = approxBytes)
    }

    override fun setActiveSurface(surface: NativeClientSurface, nowMs: Long) {
        val ffiSurface = buildFfiSurface(surface)
        val method = findKotlinMethod(handleClass, "setActiveSurface", paramCount = 2)
        method.invoke(handle, ffiSurface, toULongArg(method.parameterTypes[1], nowMs))
    }

    override fun sendRpcRequest(
        spec: NativeClientRpcSpec,
        socketId: String,
        attachmentEpoch: Long,
        clientRequestId: String?,
        sendViaPen: Boolean,
        nowMs: Long,
    ): NativeClientOutboundFrame {
        val ffiSpec = constructFfiRpcRequestSpec(spec)
        val method = findKotlinMethod(handleClass, "sendRpcRequest", paramCount = 6)
        val frame = method.invoke(
            handle,
            ffiSpec,
            socketId,
            toULongArg(method.parameterTypes[2], attachmentEpoch),
            clientRequestId,
            sendViaPen,
            toULongArg(method.parameterTypes[5], nowMs),
        ) ?: error("NativeClientHandle.sendRpcRequest returned null")
        val frameClass = frame.javaClass
        return NativeClientOutboundFrame(
            environmentId = readKotlinProperty(frame, frameClass, "environmentId")?.toString().orEmpty(),
            socketId = readKotlinProperty(frame, frameClass, "socketId")?.toString().orEmpty(),
            attachmentEpoch = toLong(readKotlinProperty(frame, frameClass, "attachmentEpoch")),
            requestId = readKotlinProperty(frame, frameClass, "requestId")?.toString(),
            clientRequestId = readKotlinProperty(frame, frameClass, "clientRequestId")?.toString(),
            subscriptionId = readKotlinProperty(frame, frameClass, "subscriptionId")?.toString(),
            payloadJson = readKotlinProperty(frame, frameClass, "payloadJson")?.toString().orEmpty(),
        )
    }

    override fun canonicalMethod(method: String): String {
        return try {
            val topLevel = Class.forName("$packagePrefix.Goat_client_coreKt")
            val fn = topLevel.getMethod("canonicalHostWsMethod", String::class.java)
            fn.invoke(null, method)?.toString() ?: method
        } catch (_: Throwable) {
            normalizeCanonicalHostWsMethodFallback(method)
        }
    }

    override fun willResignActive(nowMs: Long): NativeClientLifecycleReport {
        val method = findKotlinMethod(handleClass, "willResignActive", paramCount = 1)
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseLifecycleReport(report)
    }

    override fun quiesceAndClose(deadlineMs: Long, nowMs: Long): NativeClientQuiesceReport {
        val method = findKotlinMethod(handleClass, "quiesceAndClose", paramCount = 2)
        val report = method.invoke(
            handle,
            toULongArg(method.parameterTypes[0], deadlineMs),
            toULongArg(method.parameterTypes[1], nowMs),
        )
        return parseQuiesceReport(report)
    }

    override fun resumeWrites(nowMs: Long): NativeClientLifecycleReport {
        val method = findKotlinMethod(handleClass, "resumeWrites", paramCount = 1)
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseLifecycleReport(report)
    }

    override fun trimMemory(keepActiveSurface: Boolean) {
        val method = findKotlinMethod(handleClass, "trimMemory", paramCount = 1)
        method.invoke(handle, keepActiveSurface)
    }

    override fun ffiMetrics(): FfiBoundaryMetricsSnapshot {
        val method = findKotlinMethod(handleClass, "ffiMetrics", paramCount = 0)
        val raw = method.invoke(handle) ?: return FfiBoundaryMetricsSnapshot()
        val c = raw.javaClass
        return FfiBoundaryMetricsSnapshot(
            rustInternalEventsTotal = toLong(readKotlinProperty(raw, c, "rustInternalEventsTotal")),
            ffiCallsTotal = toLong(readKotlinProperty(raw, c, "ffiCallsTotal")),
            ffiBytesOutTotal = toLong(readKotlinProperty(raw, c, "ffiBytesOutTotal")),
            wakeSignalsTotal = toLong(readKotlinProperty(raw, c, "wakeSignalsTotal")),
            coalescedBatchesTotal = toLong(readKotlinProperty(raw, c, "coalescedBatchesTotal")),
            offscreenSuppressedEventsTotal = toLong(readKotlinProperty(raw, c, "offscreenSuppressedEventsTotal")),
        )
    }

    override fun shutdown(nowMs: Long): NativeClientQuiesceReport {
        val method = findKotlinMethod(handleClass, "shutdown", paramCount = 1)
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseQuiesceReport(report)
    }

    private fun constructFfiRpcRequestSpec(spec: NativeClientRpcSpec): Any {
        val specClass = Class.forName("$packagePrefix.FfiRpcRequestSpec")
        // Kotlin value-class ULong? parameter may generate either a 4-param constructor or a
        // 5-param synthetic constructor ending with DefaultConstructorMarker.
        val directCtor = specClass.declaredConstructors.firstOrNull { it.parameterCount == 4 }
        if (directCtor != null) {
            directCtor.isAccessible = true
            val timeoutArg = spec.timeoutMs?.let { toULongArg(directCtor.parameterTypes[3], it) }
            return directCtor.newInstance(spec.environmentId, spec.method, spec.paramsJson, timeoutArg)
        }
        val markerCtor = specClass.declaredConstructors.first { it.parameterCount == 5 }
        markerCtor.isAccessible = true
        val timeoutArg = spec.timeoutMs?.let { toULongArg(markerCtor.parameterTypes[3], it) }
        return markerCtor.newInstance(spec.environmentId, spec.method, spec.paramsJson, timeoutArg, null)
    }

    private fun buildFfiSurface(surface: NativeClientSurface): Any = when (surface) {
        NativeClientSurface.Workspace -> Class.forName("$packagePrefix.FfiClientSurface\$Workspace")
            .getField("INSTANCE").get(null)
        NativeClientSurface.Background -> Class.forName("$packagePrefix.FfiClientSurface\$Background")
            .getField("INSTANCE").get(null)
        is NativeClientSurface.Thread -> Class.forName("$packagePrefix.FfiClientSurface\$Thread")
            .getConstructor(String::class.java, String::class.java)
            .newInstance(surface.environmentId, surface.threadId)
        is NativeClientSurface.Bot -> Class.forName("$packagePrefix.FfiClientSurface\$Bot")
            .getConstructor(String::class.java, String::class.java)
            .newInstance(surface.environmentId, surface.botId)
        is NativeClientSurface.Terminal -> Class.forName("$packagePrefix.FfiClientSurface\$Terminal")
            .getConstructor(String::class.java, String::class.java, String::class.java)
            .newInstance(surface.environmentId, surface.threadId, surface.sessionId)
        is NativeClientSurface.Review -> Class.forName("$packagePrefix.FfiClientSurface\$Review")
            .getConstructor(String::class.java, String::class.java)
            .newInstance(surface.environmentId, surface.threadId)
    }

    private fun parseChangeItem(raw: Any): NativeClientChange {
        val c = raw.javaClass
        val simpleName = c.simpleName
        return when {
            simpleName.contains("RpcResponseReceived", ignoreCase = true) -> NativeClientChange(
                kind = NativeClientChangeKind.RPC_RESPONSE,
                environmentId = readKotlinProperty(raw, c, "environmentId")?.toString(),
                threadId = null,
                requestId = readKotlinProperty(raw, c, "requestId")?.toString(),
                payloadJson = readKotlinProperty(raw, c, "resultJson")?.toString().orEmpty(),
                sequence = toLong(readKotlinProperty(raw, c, "revision")),
                rpcOk = (readKotlinProperty(raw, c, "ok") as? Boolean) ?: false,
                rpcErrorCode = readKotlinProperty(raw, c, "errorCode")?.toString(),
            )
            simpleName.contains("SocketStateChanged", ignoreCase = true) -> NativeClientChange(
                kind = NativeClientChangeKind.SUPERVISOR_STATE,
                environmentId = readKotlinProperty(raw, c, "environmentId")?.toString(),
                threadId = null,
                requestId = null,
                payloadJson = "",
                sequence = toLong(readKotlinProperty(raw, c, "revision")),
                socketId = readKotlinProperty(raw, c, "socketId")?.toString(),
                socketConnected = (readKotlinProperty(raw, c, "connected") as? Boolean) ?: false,
                attachmentEpoch = toLong(readKotlinProperty(raw, c, "attachmentEpoch")),
            )
            simpleName.contains("VisibleThreadDelta", ignoreCase = true) -> NativeClientChange(
                kind = NativeClientChangeKind.THREAD_FEED_DELTA,
                environmentId = readKotlinProperty(raw, c, "environmentId")?.toString(),
                threadId = readKotlinProperty(raw, c, "threadId")?.toString(),
                requestId = null,
                payloadJson = readKotlinProperty(raw, c, "text")?.toString().orEmpty(),
                sequence = toLong(readKotlinProperty(raw, c, "revision")),
            )
            else -> {
                val lower = simpleName.lowercase()
                val kind = when {
                    lower.contains("workspace") -> NativeClientChangeKind.WORKSPACE_DELTA
                    lower.contains("markdown") -> NativeClientChangeKind.MARKDOWN_SNAPSHOT
                    lower.contains("terminal") -> NativeClientChangeKind.TERMINAL_OUTPUT
                    lower.contains("diff") -> NativeClientChangeKind.DIFF_UPDATED
                    lower.contains("files") -> NativeClientChangeKind.FILES_UPDATED
                    lower.contains("pr") -> NativeClientChangeKind.PR_UPDATED
                    lower.contains("notification") || lower.contains("inbox") -> NativeClientChangeKind.NOTIFICATION_UPDATED
                    else -> NativeClientChangeKind.UNKNOWN
                }
                NativeClientChange(
                    kind = kind,
                    environmentId = readKotlinProperty(raw, c, "environmentId")?.toString(),
                    threadId = readKotlinProperty(raw, c, "threadId")?.toString(),
                    requestId = readKotlinProperty(raw, c, "requestId")?.toString(),
                    payloadJson = readKotlinProperty(raw, c, "resultJson")?.toString()
                        ?: readKotlinProperty(raw, c, "text")?.toString()
                        ?: "",
                    sequence = toLong(readKotlinProperty(raw, c, "revision")),
                )
            }
        }
    }

    private fun parseQuiesceReport(report: Any?): NativeClientQuiesceReport {
        if (report == null) {
            return NativeClientQuiesceReport(
                lifecycleGeneration = 0L,
                safeToSuspend = false,
                totalOpenConnectionsAfter = 1,
            )
        }
        val c = report.javaClass
        val safeToSuspend = (readKotlinProperty(report, c, "safeToSuspend") as? Boolean) ?: false
        val totalOpen = toLong(readKotlinProperty(report, c, "totalOpenConnectionsAfter")).toInt()
        val generation = toLong(
            readKotlinProperty(report, c, "lifecycleGeneration")
                ?: readKotlinProperty(report, c, "generation"),
        )
        return NativeClientQuiesceReport(
            lifecycleGeneration = generation,
            safeToSuspend = safeToSuspend,
            totalOpenConnectionsAfter = if (safeToSuspend) totalOpen else maxOf(1, totalOpen),
        )
    }

    private fun parseLifecycleReport(report: Any?): NativeClientLifecycleReport {
        if (report == null) return NativeClientLifecycleReport(0L, resumed = false)
        val c = report.javaClass
        val generation = toLong(
            readKotlinProperty(report, c, "lifecycleGeneration")
                ?: readKotlinProperty(report, c, "generation"),
        )
        return NativeClientLifecycleReport(
            lifecycleGeneration = generation,
            resumed = true,
        )
    }

    private fun findKotlinMethod(clazz: Class<*>, baseName: String, paramCount: Int): Method =
        clazz.methods.firstOrNull { m ->
            m.parameterCount == paramCount && (m.name == baseName || m.name.startsWith("$baseName-"))
        } ?: throw NoSuchMethodException("Method $baseName/$paramCount not found on ${clazz.name}")

    private fun readKotlinProperty(target: Any, clazz: Class<*>, camelName: String): Any? {
        val getterPrefix = "get" + camelName.replaceFirstChar { it.uppercaseChar() }
        val getter = clazz.methods.firstOrNull { m ->
            m.parameterCount == 0 && (m.name == getterPrefix || m.name.startsWith("$getterPrefix-"))
        }
        if (getter != null) {
            return runCatching { getter.invoke(target) }.getOrNull()
        }
        return runCatching { clazz.getDeclaredField(camelName).apply { isAccessible = true }.get(target) }.getOrNull()
    }

    private fun toLong(value: Any?): Long = when (value) {
        is Number -> value.toLong()
        is ULong -> value.toLong()
        is UInt -> value.toLong()
        else -> 0L
    }

    private fun toULongArg(paramType: Class<*>, value: Long): Any = when (paramType) {
        java.lang.Long.TYPE, java.lang.Long::class.java -> value
        ULong::class.java -> value.toULong()
        else -> value
    }

    companion object {
        const val UNIFFI_PACKAGE = "expo.modules.goatpenrs.core"

        fun isAvailable(): Boolean = runCatching {
            Class.forName("$UNIFFI_PACKAGE.NativeClientHandle")
            true
        }.getOrDefault(false)

        fun tryOpen(config: NativeClientRuntimeConfig): Result<UniFFINativeClientBridge> = runCatching {
            val handleClass = Class.forName("$UNIFFI_PACKAGE.NativeClientHandle")
            val topLevel = Class.forName("$UNIFFI_PACKAGE.Goat_client_coreKt")
            val defaultConfigFn = topLevel.methods.first { m ->
                m.name == "defaultNativeClientConfig" && m.parameterCount == 1
            }
            val baseConfig = defaultConfigFn.invoke(null, config.conversationDbPath)
                ?: error("defaultNativeClientConfig returned null")
            val configClass = baseConfig.javaClass
            val handle = handleClass.getConstructor(configClass).newInstance(baseConfig)
            UniFFINativeClientBridge(handle = handle, handleClass = handleClass)
        }

        fun normalizeCanonicalHostWsMethodFallback(method: String): String =
            method.trim().replace('.', '_')
    }
}
