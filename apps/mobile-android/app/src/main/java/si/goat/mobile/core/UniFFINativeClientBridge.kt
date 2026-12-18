package si.goat.mobile.core

import java.lang.reflect.Proxy

/**
 * Real UniFFI JNA adapter over `expo.modules.goatpenrs.core.NativeClientHandle` generated from
 * `crates/goat2-client-ffi` (`M1-INT` #6467).
 *
 * Uses reflection against the canonical UniFFI package (`expo.modules.goatpenrs.core`) so
 * `:app` compiles cleanly in both standalone JVM test mode (without pre-generated `.so`/`.kt`)
 * AND full `-PgoatIncludeSharedNativeLibs=true` builds where `goat_client_core.kt` +
 * `libgoat2_client_ffi.so` are linked. Fails honestly when the native runtime is absent.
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
            if (method.name == "onWake" || method.name == "onChangeAvailable") {
                onWake()
            }
            Unit
        }
        val method = handleClass.methods.first { it.name == "subscribeWake" }
        val result = method.invoke(handle, proxy)
        return toLong(result)
    }

    override fun unsubscribeWake(subscriptionId: Long): Boolean {
        val method = handleClass.methods.first { it.name == "unsubscribeWake" }
        val result = method.invoke(handle, toULongArg(method.parameterTypes[0], subscriptionId))
        return (result as? Boolean) ?: false
    }

    override fun drainChanges(byteBudget: Long): NativeClientChangeBatch {
        val method = handleClass.methods.first { it.name == "drainChanges" }
        val raw = method.invoke(handle, toULongArg(method.parameterTypes[0], byteBudget))
            ?: return NativeClientChangeBatch(emptyList(), hasMore = false)
        val rawClass = raw.javaClass
        val hasMore = readProperty(raw, rawClass, "hasMore") as? Boolean ?: false
        val bytesOut = toLong(readProperty(raw, rawClass, "bytesOut"))
        val rawChanges = readProperty(raw, rawClass, "changes") as? List<*> ?: emptyList<Any?>()
        val parsed = rawChanges.mapNotNull { item -> item?.let(::parseChangeItem) }
        return NativeClientChangeBatch(changes = parsed, hasMore = hasMore, bytesOut = bytesOut)
    }

    override fun setActiveSurface(surface: NativeClientSurface, nowMs: Long) {
        val ffiSurface = buildFfiSurface(surface)
        val method = handleClass.methods.first { it.name == "setActiveSurface" }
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
        val specClass = Class.forName("$packagePrefix.FfiRpcRequestSpec")
        val specCtor = specClass.constructors.first { it.parameterCount == 4 }
        val timeoutArg = spec.timeoutMs?.let { toULongArg(specCtor.parameterTypes[3], it) }
        val ffiSpec = specCtor.newInstance(spec.environmentId, spec.method, spec.paramsJson, timeoutArg)

        val method = handleClass.methods.first { it.name == "sendRpcRequest" }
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
            environmentId = readProperty(frame, frameClass, "environmentId")?.toString().orEmpty(),
            socketId = readProperty(frame, frameClass, "socketId")?.toString().orEmpty(),
            attachmentEpoch = toLong(readProperty(frame, frameClass, "attachmentEpoch")),
            requestId = readProperty(frame, frameClass, "requestId")?.toString(),
            clientRequestId = readProperty(frame, frameClass, "clientRequestId")?.toString(),
            subscriptionId = readProperty(frame, frameClass, "subscriptionId")?.toString(),
            payloadJson = readProperty(frame, frameClass, "payloadJson")?.toString().orEmpty(),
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
        val method = handleClass.methods.first { it.name == "willResignActive" }
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseLifecycleReport(report)
    }

    override fun quiesceAndClose(deadlineMs: Long, nowMs: Long): NativeClientQuiesceReport {
        val method = handleClass.methods.first { it.name == "quiesceAndClose" }
        val report = method.invoke(
            handle,
            toULongArg(method.parameterTypes[0], deadlineMs),
            toULongArg(method.parameterTypes[1], nowMs),
        )
        return parseQuiesceReport(report)
    }

    override fun resumeWrites(nowMs: Long): NativeClientLifecycleReport {
        val method = handleClass.methods.first { it.name == "resumeWrites" }
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseLifecycleReport(report)
    }

    override fun trimMemory(keepActiveSurface: Boolean) {
        val method = handleClass.methods.first { it.name == "trimMemory" }
        method.invoke(handle, keepActiveSurface)
    }

    override fun ffiMetrics(): FfiBoundaryMetricsSnapshot {
        val method = handleClass.methods.first { it.name == "ffiMetrics" }
        val raw = method.invoke(handle) ?: return FfiBoundaryMetricsSnapshot()
        val c = raw.javaClass
        return FfiBoundaryMetricsSnapshot(
            rustInternalEventsTotal = toLong(readProperty(raw, c, "rustInternalEventsTotal")),
            ffiCallsTotal = toLong(readProperty(raw, c, "ffiCallsTotal")),
            ffiBytesOutTotal = toLong(readProperty(raw, c, "ffiBytesOutTotal")),
            wakeSignalsTotal = toLong(readProperty(raw, c, "wakeSignalsTotal")),
            coalescedBatchesTotal = toLong(readProperty(raw, c, "coalescedBatchesTotal")),
            offscreenSuppressedEventsTotal = toLong(readProperty(raw, c, "offscreenSuppressedEventsTotal")),
        )
    }

    override fun shutdown(nowMs: Long): NativeClientQuiesceReport {
        val method = handleClass.methods.first { it.name == "shutdown" }
        val report = method.invoke(handle, toULongArg(method.parameterTypes[0], nowMs))
        return parseQuiesceReport(report)
    }

    private fun buildFfiSurface(surface: NativeClientSurface): Any {
        return when (surface) {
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
    }

    private fun parseChangeItem(raw: Any): NativeClientChange {
        val c = raw.javaClass
        val simpleName = c.simpleName.lowercase()
        val kind = when {
            simpleName.contains("workspace") -> NativeClientChangeKind.WORKSPACE_DELTA
            simpleName.contains("thread") || simpleName.contains("feed") -> NativeClientChangeKind.THREAD_FEED_DELTA
            simpleName.contains("markdown") -> NativeClientChangeKind.MARKDOWN_SNAPSHOT
            simpleName.contains("rpc") -> NativeClientChangeKind.RPC_RESPONSE
            simpleName.contains("supervisor") -> NativeClientChangeKind.SUPERVISOR_STATE
            simpleName.contains("terminal") -> NativeClientChangeKind.TERMINAL_OUTPUT
            simpleName.contains("diff") -> NativeClientChangeKind.DIFF_UPDATED
            simpleName.contains("files") -> NativeClientChangeKind.FILES_UPDATED
            simpleName.contains("pr") -> NativeClientChangeKind.PR_UPDATED
            simpleName.contains("notification") -> NativeClientChangeKind.NOTIFICATION_UPDATED
            else -> NativeClientChangeKind.UNKNOWN
        }
        return NativeClientChange(
            kind = kind,
            environmentId = readProperty(raw, c, "environmentId")?.toString(),
            threadId = readProperty(raw, c, "threadId")?.toString(),
            requestId = readProperty(raw, c, "requestId")?.toString(),
            payloadJson = readProperty(raw, c, "payloadJson")?.toString()
                ?: readProperty(raw, c, "json")?.toString()
                ?: raw.toString(),
            sequence = toLong(readProperty(raw, c, "sequence")),
        )
    }

    private fun parseQuiesceReport(report: Any?): NativeClientQuiesceReport {
        if (report == null) return NativeClientQuiesceReport(0L, safeToSuspend = false, remainingOpenHandles = 1)
        val c = report.javaClass
        return NativeClientQuiesceReport(
            lifecycleGeneration = toLong(readProperty(report, c, "lifecycleGeneration")),
            safeToSuspend = (readProperty(report, c, "safeToSuspend") as? Boolean) ?: false,
            remainingOpenHandles = toLong(readProperty(report, c, "remainingOpenHandles")).toInt(),
        )
    }

    private fun parseLifecycleReport(report: Any?): NativeClientLifecycleReport {
        if (report == null) return NativeClientLifecycleReport(0L, resumed = false)
        val c = report.javaClass
        return NativeClientLifecycleReport(
            lifecycleGeneration = toLong(readProperty(report, c, "lifecycleGeneration")),
            resumed = true,
        )
    }

    private fun readProperty(target: Any, clazz: Class<*>, camelName: String): Any? {
        val getterName = "get" + camelName.replaceFirstChar { it.uppercaseChar() }
        return runCatching { clazz.getMethod(getterName).invoke(target) }
            .recoverCatching { clazz.getField(camelName).get(target) }
            .getOrNull()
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
            val configClass = Class.forName("$UNIFFI_PACKAGE.FfiNativeClientConfig")
            val ctor = configClass.constructors.first()
            val args = ctor.parameterTypes.mapIndexed { idx, type ->
                when (idx) {
                    0 -> config.conversationDbPath
                    1 -> config.shellDbPath
                    2 -> config.deviceId
                    3 -> config.deviceName
                    4 -> config.penChannel
                    else -> if (type == Boolean::class.javaPrimitiveType) false else null
                }
            }.toTypedArray()
            val ffiConfig = ctor.newInstance(*args)
            val handle = handleClass.getConstructor(configClass).newInstance(ffiConfig)
            UniFFINativeClientBridge(handle = handle, handleClass = handleClass)
        }

        fun normalizeCanonicalHostWsMethodFallback(method: String): String =
            method.trim().replace('.', '_')
    }
}
