package si.goat.mobile.core

import si.goat.mobile.core.UniFFIReflectionSupport.constructRecord
import si.goat.mobile.core.UniFFIReflectionSupport.readBoolean
import si.goat.mobile.core.UniFFIReflectionSupport.readInt
import si.goat.mobile.core.UniFFIReflectionSupport.readLong
import si.goat.mobile.core.UniFFIReflectionSupport.readNullableInt
import si.goat.mobile.core.UniFFIReflectionSupport.readNullableLong
import si.goat.mobile.core.UniFFIReflectionSupport.readNullableString
import si.goat.mobile.core.UniFFIReflectionSupport.readProperty
import si.goat.mobile.core.UniFFIReflectionSupport.readString

/**
 * Pure DTO mappers translating generated `expo.modules.goatpenrs.core.*` UniFFI Kotlin records
 * into pure-Kotlin [NativeClientBridge] models.
 */
internal object UniFFINativeClientParsers {

    fun buildFfiClientSurface(surface: NativeClientSurface): Any = when (surface) {
        NativeClientSurface.Workspace ->
            Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Workspace")
                .getField("INSTANCE")
                .get(null)!!

        NativeClientSurface.Background ->
            Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Background")
                .getField("INSTANCE")
                .get(null)!!

        is NativeClientSurface.Thread ->
            constructRecord(
                Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Thread"),
                surface.environmentId,
                surface.threadId,
            )

        is NativeClientSurface.Review ->
            constructRecord(
                Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Review"),
                surface.environmentId,
                surface.threadId,
            )

        is NativeClientSurface.Terminal ->
            constructRecord(
                Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Terminal"),
                surface.environmentId,
                surface.threadId,
                surface.sessionId,
            )

        is NativeClientSurface.Bot ->
            constructRecord(
                Class.forName("${UniFFINativeClientBridge.PKG}.FfiClientSurface\$Bot"),
                surface.environmentId,
                surface.botId,
            )
    }

    fun parseOutboundFrame(raw: Any): NativeRpcOutboundFrame = NativeRpcOutboundFrame(
        environmentId = readString(raw, "environmentId"),
        socketId = readString(raw, "socketId"),
        attachmentEpoch = readLong(raw, "attachmentEpoch"),
        requestId = readNullableString(raw, "requestId"),
        clientRequestId = readNullableString(raw, "clientRequestId"),
        subscriptionId = readNullableString(raw, "subscriptionId"),
        payloadJson = readString(raw, "payloadJson"),
    )

    fun parseClientChange(raw: Any): NativeClientChange = when (raw.javaClass.simpleName) {
        "VisibleThreadDelta" -> NativeClientChange(
            kind = NativeChangeKind.VISIBLE_THREAD_DELTA,
            environmentId = readString(raw, "environmentId"),
            threadId = readString(raw, "threadId"),
            itemId = readString(raw, "itemId"),
            text = readString(raw, "text"),
            isFinal = readBoolean(raw, "isFinal"),
            revision = readLong(raw, "revision"),
        )

        "InboxSummaryUpdated" -> NativeClientChange(
            kind = NativeChangeKind.INBOX_SUMMARY_UPDATED,
            needsYouCount = readInt(raw, "needsYouCount"),
            runningCount = readInt(raw, "runningCount"),
            unreadDoneCount = readInt(raw, "unreadDoneCount"),
            totalUnreadCount = readInt(raw, "totalUnreadCount"),
            revision = readLong(raw, "revision"),
        )

        "WorkspaceInvalidated" -> NativeClientChange(
            kind = NativeChangeKind.WORKSPACE_INVALIDATED,
            environmentId = readString(raw, "environmentId"),
            revision = readLong(raw, "revision"),
        )

        "SocketStateChanged" -> NativeClientChange(
            kind = NativeChangeKind.SOCKET_STATE_CHANGED,
            environmentId = readString(raw, "environmentId"),
            socketId = readString(raw, "socketId"),
            connected = readBoolean(raw, "connected"),
            attachmentEpoch = readLong(raw, "attachmentEpoch"),
            closeCode = readNullableInt(raw, "closeCode"),
            revision = readLong(raw, "revision"),
        )

        "RpcResponseReceived" -> NativeClientChange(
            kind = NativeChangeKind.RPC_RESPONSE_RECEIVED,
            environmentId = readString(raw, "environmentId"),
            requestId = readString(raw, "requestId"),
            method = readString(raw, "method"),
            ok = readBoolean(raw, "ok", true),
            resultJson = readNullableString(raw, "resultJson"),
            errorCode = readNullableLong(raw, "errorCode"),
            revision = readLong(raw, "revision"),
        )

        "RpcProgressReceived" -> NativeClientChange(
            kind = NativeChangeKind.RPC_PROGRESS_RECEIVED,
            environmentId = readString(raw, "environmentId"),
            requestId = readString(raw, "requestId"),
            method = readString(raw, "method"),
            revision = readLong(raw, "revision"),
        )

        "OutboxDelivered" -> NativeClientChange(
            kind = NativeChangeKind.OUTBOX_DELIVERED,
            clientRequestId = readString(raw, "clientRequestId"),
            revision = readLong(raw, "revision"),
        )

        "ResyncRequested" -> NativeClientChange(
            kind = NativeChangeKind.RESYNC_REQUESTED,
            threadId = readString(raw, "threadId"),
            itemId = readString(raw, "itemId"),
            revision = readLong(raw, "revision"),
        )

        else -> NativeClientChange(kind = NativeChangeKind.UNKNOWN)
    }

    fun parseOutboxEntry(raw: Any): NativeOutboxEntryRecord {
        val statusName = readProperty(raw, "status")?.toString().orEmpty().uppercase()
        val status = when (statusName) {
            "IN_FLIGHT" -> OutboxStatus.SENDING
            "FAILED_PERMANENT" -> OutboxStatus.FAILED
            else -> OutboxStatus.QUEUED
        }
        return NativeOutboxEntryRecord(
            entryId = readString(raw, "entryId"),
            clientRequestId = readString(raw, "clientRequestId"),
            environmentId = readString(raw, "environmentId"),
            threadId = readString(raw, "scopeId"),
            payloadJson = readString(raw, "payloadJson"),
            status = status,
            lastError = readNullableString(raw, "lastError"),
        )
    }

    fun parseLifecycleReport(raw: Any?): NativeLifecycleReport {
        if (raw == null) return NativeLifecycleReport(0L)
        val gen = readNullableLong(raw, "lifecycleGeneration") ?: readLong(raw, "generation")
        return NativeLifecycleReport(lifecycleGeneration = gen)
    }

    fun parseQuiesceReport(raw: Any?): NativeQuiesceReport {
        if (raw == null) return NativeQuiesceReport(1, 0, false)
        val openAfter = readInt(raw, "totalOpenConnectionsAfter", 1)
        val activeAfter = readInt(raw, "totalActiveTransactionsAfter", 0)
        val safe = readBoolean(raw, "safeToSuspend", false)
        return NativeQuiesceReport(
            totalOpenConnectionsAfter = if (safe) openAfter else maxOf(1, openAfter),
            totalActiveTransactionsAfter = activeAfter,
            safeToSuspend = safe && openAfter == 0,
        )
    }

    fun extractMarkdownText(snapshot: Any?): String? {
        if (snapshot == null) return null
        val blocks = buildList {
            (readProperty(snapshot, "committedBlocks") as? List<*>)?.filterNotNull()?.let(::addAll)
            (readProperty(snapshot, "tailBlocks") as? List<*>)?.filterNotNull()?.let(::addAll)
        }
        if (blocks.isEmpty()) return null
        val sb = StringBuilder()
        for (block in blocks) {
            val nodes = readProperty(block, "nodes") as? List<*> ?: continue
            for (node in nodes.filterNotNull()) {
                val text = readNullableString(node, "text")
                    ?: readNullableString(node, "code")
                    ?: readNullableString(node, "raw")
                if (!text.isNullOrEmpty()) {
                    if (sb.isNotEmpty()) sb.append('\n')
                    sb.append(text)
                }
            }
        }
        return sb.toString().ifEmpty { null }
    }
}
