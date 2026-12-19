package si.goat.mobile.core

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/**
 * Host-authoritative metadata retained per [InboxItem.id] from `HostFrame::Inbox` so Path 5
 * (`respondToInboxItem` / `answerInboxQuestion`) dispatches exact `ClientFrame::ResolveRequest`
 * payloads (`threadId`, `requestId`, `outcome`, `optionId`, `answers`).
 */
internal data class InboxResolutionMeta(
    val itemId: String,
    val environmentId: String,
    val threadId: String,
    val requestId: String,
    val source: String,
    val firstQuestionId: String?,
    val options: List<Pair<String, String>>,
)

/**
 * Decodes real `goat2-contracts` `HostFrame` subscription frames (`phone_hello`, `cards_reset`,
 * `card_changed`, `cards_changed`, `card_removed`, `cards_caught_up`, `inbox`, `thread_reset`,
 * `thread_event`, `thread_event_batch`, `thread_caught_up`, `error`) arriving over the live Pen
 * WebSocket and projects them into [WorkspaceSnapshot] and [ThreadDetailSnapshot].
 */
internal class LiveGoatCoreClientFrames(
    private val workspaceFlow: MutableStateFlow<WorkspaceSnapshot>,
    private val threadFlows: ConcurrentHashMap<String, MutableStateFlow<ThreadDetailSnapshot?>>,
    private val latestSeqByThread: ConcurrentHashMap<String, Long>,
    private val defaultThreadSnapshot: (String) -> ThreadDetailSnapshot,
    private val isConnected: (String) -> Boolean,
    private val clockMs: () -> Long,
) {
    private val cardsLock = Any()
    private val cardsByEnv = LinkedHashMap<String, LinkedHashMap<String, ThreadSummary>>()

    private val inboxLock = Any()
    private val inboxByEnv = LinkedHashMap<String, List<InboxItem>>()
    private val inboxMetaById = ConcurrentHashMap<String, InboxResolutionMeta>()
    private val pendingInboxParts = LinkedHashMap<String, PendingInboxParts>()

    private data class PendingInboxParts(
        val snapshotId: String,
        var nextIndex: Int,
        val items: MutableList<JSONObject>,
    )

    fun inboxResolutionMeta(itemId: String): InboxResolutionMeta? = inboxMetaById[itemId]

    fun clearEnvironment(environmentId: String) {
        synchronized(cardsLock) { cardsByEnv.remove(environmentId) }
        synchronized(inboxLock) {
            inboxByEnv.remove(environmentId)
            pendingInboxParts.remove(environmentId)
        }
        publishCards()
        publishInbox()
    }

    fun handleInboundFrame(environmentId: String, rawJson: String) {
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return
        when (root.optString("type", "")) {
            "phone_hello" -> handlePhoneHello(environmentId, root)
            "cards_reset" -> handleCardsReset(environmentId, root)
            "card_changed" -> root.optJSONObject("card")?.let { card ->
                upsertCards(environmentId, listOf(card))
            }
            "cards_changed" -> {
                val arr = root.optJSONArray("cards") ?: return
                val list = ArrayList<JSONObject>(arr.length())
                for (i in 0 until arr.length()) arr.optJSONObject(i)?.let(list::add)
                if (list.isNotEmpty()) upsertCards(environmentId, list)
            }
            "card_removed" -> {
                val threadId = root.optString("threadId", "").trim()
                if (threadId.isNotEmpty()) removeCard(environmentId, threadId)
            }
            "cards_caught_up" -> {
                val count = synchronized(cardsLock) { cardsByEnv[environmentId]?.size ?: 0 }
                GoatCoreLog.i("Cards caught up env=$environmentId count=$count")
                publishCards()
            }
            "inbox" -> handleInboxFrame(environmentId, root)
            "thread_reset" -> handleThreadReset(environmentId, root)
            "thread_event" -> {
                val rawThreadId = root.optString("threadId", "").trim()
                val line = root.optJSONObject("line") ?: return
                if (rawThreadId.isNotEmpty()) applyThreadLines(environmentId, rawThreadId, listOf(line), replace = false)
            }
            "thread_event_batch" -> {
                val rawThreadId = root.optString("threadId", "").trim()
                val arr = root.optJSONArray("lines") ?: return
                if (rawThreadId.isEmpty()) return
                val lines = ArrayList<JSONObject>(arr.length())
                for (i in 0 until arr.length()) arr.optJSONObject(i)?.let(lines::add)
                applyThreadLines(environmentId, rawThreadId, lines, replace = false)
            }
            "error" -> {
                val code = root.optString("code", "unknown")
                val msg = root.optString("message", "")
                val reqId = root.optString("reqId", "")
                val subId = root.optString("subId", "")
                GoatCoreLog.w("Host error frame env=$environmentId code=$code reqId=$reqId subId=$subId msg=$msg")
            }
        }
    }

    private fun handlePhoneHello(environmentId: String, root: JSONObject) {
        val reportedEnv = root.optString("environmentId", "").trim()
        val label = root.optString("label", "").trim()
        GoatCoreLog.i("Received phone_hello env=$environmentId reportedEnv=$reportedEnv label=$label")
        if (label.isNotEmpty()) {
            workspaceFlow.update { current ->
                val conn = current.connectionState
                val updatedConn = if (conn is CoreConnectionState.Connected && conn.environmentId == environmentId) {
                    conn.copy(environmentName = label)
                } else {
                    conn
                }
                current.copy(
                    connectionState = updatedConn,
                    activeEnvironmentName = if (current.activeEnvironmentName.isNullOrBlank()) label else current.activeEnvironmentName,
                )
            }
        }
    }

    private fun handleCardsReset(environmentId: String, root: JSONObject) {
        val remoteNodeId = root.optJSONObject("machine")?.optString("nodeId", "").orEmpty().trim()
        synchronized(cardsLock) {
            if (remoteNodeId.isEmpty()) {
                cardsByEnv.remove(environmentId)
            } else {
                cardsByEnv[environmentId]?.entries?.removeAll { (_, card) ->
                    card.environmentId == remoteNodeId
                }
            }
        }
        publishCards()
    }

    private fun upsertCards(environmentId: String, cards: List<JSONObject>) {
        val hostsById = workspaceFlow.value.hosts.associateBy { it.id }
        val defaultEnvName = hostsById[environmentId]?.name
            ?: workspaceFlow.value.activeEnvironmentName
            ?: environmentId
        val nowMs = clockMs()
        synchronized(cardsLock) {
            val envCards = cardsByEnv.getOrPut(environmentId) { LinkedHashMap() }
            for (card in cards) {
                val parsed = parseThreadCard(environmentId, defaultEnvName, card, nowMs) ?: continue
                envCards[parsed.id] = parsed
            }
        }
        publishCards()
    }

    private fun removeCard(environmentId: String, rawThreadId: String) {
        val scopedId = HostScopedThreadId.format(environmentId, rawThreadId)
        synchronized(cardsLock) {
            cardsByEnv[environmentId]?.remove(scopedId)
        }
        publishCards()
    }

    private fun publishCards() {
        val all = synchronized(cardsLock) {
            cardsByEnv.values.flatMap { it.values }
        }.sortedWith(
            compareByDescending<ThreadSummary> { it.isPinned }
                .thenByDescending { it.updatedEpochMs },
        )
        workspaceFlow.update { current ->
            current.copy(
                threads = all,
                cacheSummary = current.cacheSummary.copy(
                    cachedThreadsCount = all.size,
                    durableMetadataPreserved = true,
                ),
            )
        }
    }

    private fun handleInboxFrame(environmentId: String, root: JSONObject) {
        val itemsArr = root.optJSONArray("items") ?: JSONArray()
        val part = root.optJSONObject("part")
        val completedItems: List<JSONObject> = synchronized(inboxLock) {
            if (part == null) {
                pendingInboxParts.remove(environmentId)
                collectJsonObjects(itemsArr)
            } else {
                val snapshotId = part.optString("snapshotId", "")
                val index = part.optInt("index", -1)
                val last = part.optBoolean("last", false)
                val existing = pendingInboxParts[environmentId]
                val accumulator = when {
                    index == 0 -> PendingInboxParts(snapshotId, 1, collectJsonObjects(itemsArr).toMutableList())
                    existing != null && existing.snapshotId == snapshotId && existing.nextIndex == index -> {
                        existing.items.addAll(collectJsonObjects(itemsArr))
                        existing.nextIndex = index + 1
                        existing
                    }
                    else -> {
                        pendingInboxParts.remove(environmentId)
                        return
                    }
                }
                if (last) {
                    pendingInboxParts.remove(environmentId)
                    accumulator.items
                } else {
                    pendingInboxParts[environmentId] = accumulator
                    return
                }
            }
        }

        val hostsById = workspaceFlow.value.hosts.associateBy { it.id }
        val envName = hostsById[environmentId]?.name
            ?: workspaceFlow.value.activeEnvironmentName
            ?: environmentId
        val nowMs = clockMs()
        val projected = ArrayList<InboxItem>(completedItems.size)
        val metas = ArrayList<InboxResolutionMeta>(completedItems.size)
        for (obj in completedItems) {
            val status = obj.optString("status", "open").lowercase()
            if (status != "open") continue
            val (item, meta) = parseDecisionItem(environmentId, envName, obj, nowMs) ?: continue
            projected.add(item)
            metas.add(meta)
        }

        synchronized(inboxLock) {
            inboxByEnv[environmentId] = projected
            inboxMetaById.entries.removeAll { it.value.environmentId == environmentId }
            metas.forEach { inboxMetaById[it.itemId] = it }
        }
        GoatCoreLog.i("Inbox updated env=$environmentId openItems=${projected.size}")
        publishInbox()
    }

    private fun publishInbox() {
        val all = synchronized(inboxLock) {
            inboxByEnv.values.flatten()
        }
        val needsYou = all.count { it.requiresAction }
        workspaceFlow.update { current ->
            current.copy(
                inboxItems = all,
                needsYouCount = needsYou,
            )
        }
    }

    private fun handleThreadReset(environmentId: String, root: JSONObject) {
        val rawThreadId = root.optString("threadId", "").trim()
        if (rawThreadId.isEmpty()) return
        val scopedId = HostScopedThreadId.format(environmentId, rawThreadId)
        threadFlows[scopedId]?.update { current ->
            (current ?: defaultThreadSnapshot(scopedId)).copy(items = emptyList())
        }
    }

    private fun applyThreadLines(
        environmentId: String,
        rawThreadId: String,
        lines: List<JSONObject>,
        replace: Boolean,
    ) {
        val scopedId = HostScopedThreadId.format(environmentId, rawThreadId)
        val flow = threadFlows.getOrPut(scopedId) { MutableStateFlow(defaultThreadSnapshot(scopedId)) }
        var maxSeq = latestSeqByThread[scopedId] ?: 0L
        val parsedItems = ArrayList<ThreadFeedItem>()
        val resolutions = ArrayList<Pair<String, String>>()
        for ((index, line) in lines.withIndex()) {
            val seq = line.optLong("seq", 0L)
            if (seq > maxSeq) maxSeq = seq
            if (line.optString("type", "") == "request.resolved") {
                val reqId = line.optString("requestId", "").trim()
                val outcome = line.optString("outcome", "").lowercase()
                if (reqId.isNotEmpty()) resolutions.add(reqId to outcome)
                continue
            }
            LiveGoatCoreClientProjections.parseLogLine(line, index)?.let(parsedItems::add)
        }
        if (maxSeq > 0L) latestSeqByThread[scopedId] = maxSeq
        if (parsedItems.isEmpty() && resolutions.isEmpty() && !replace) return

        flow.update { current ->
            val base = current ?: defaultThreadSnapshot(scopedId)
            val merged = if (replace) parsedItems.toMutableList() else base.items.toMutableList()
            if (!replace) {
                for (item in parsedItems) {
                    val idx = merged.indexOfLast { it.id == item.id }
                    if (idx >= 0) merged[idx] = item else merged.add(item)
                }
            }
            for ((reqId, outcome) in resolutions) {
                for (i in merged.indices) {
                    val item = merged[i]
                    if (item.approval?.approvalId == reqId) {
                        val decision = when (outcome) {
                            "accept", "approved" -> InlineDecisionState.APPROVED
                            "decline", "denied", "expired", "cancelled" -> InlineDecisionState.DENIED
                            else -> item.approval.decisionState
                        }
                        merged[i] = item.copy(approval = item.approval.copy(decisionState = decision))
                    }
                }
            }
            base.copy(
                items = merged,
                isOffline = !isConnected(environmentId),
            )
        }
    }

    private fun parseThreadCard(
        environmentId: String,
        defaultEnvName: String,
        obj: JSONObject,
        nowMs: Long,
    ): ThreadSummary? {
        val rawId = obj.optString("id", "").trim()
        if (rawId.isEmpty()) return null
        val remoteMachine = obj.optJSONObject("machine")
        val envId = remoteMachine?.optString("nodeId", "").orEmpty().trim().ifEmpty { environmentId }
        val envName = remoteMachine?.optString("name", "").orEmpty().trim().ifEmpty { defaultEnvName }
        val title = obj.optString("title", "").trim().ifEmpty { "Untitled thread" }
        val projectId = obj.optString("projectId", "").trim().ifEmpty { "default" }
        val rawStatus = obj.optString("status", "idle").lowercase()
        val hasNeedsYou = obj.optJSONObject("needsYou") != null ||
            obj.optInt("openAsks", 0) > 0 ||
            rawStatus == "needs_you"
        val isRunning = !obj.optString("activeRunId", "").isNullOrBlank() ||
            rawStatus == "running" ||
            rawStatus == "working"
        val updatedRaw = obj.optString("lastActivityAt", "").ifBlank {
            obj.optString("updatedAt", "")
        }
        val updatedMs = LiveGoatCoreClientProjections.parseRfc3339Ms(updatedRaw) ?: nowMs
        val unreadFlag = obj.optBoolean("unread", false)
        val openAsks = obj.optInt("openAsks", 0)
        val unreadCount = maxOf(openAsks, if (unreadFlag) 1 else 0)
        return ThreadSummary(
            id = HostScopedThreadId.format(envId, rawId),
            title = title,
            projectName = projectId,
            environmentName = envName,
            updatedRelativeLabel = LiveGoatCoreClientProjections.formatRelativeTime(updatedMs, nowMs),
            unreadCount = unreadCount,
            needsAttention = hasNeedsYou,
            isRunning = isRunning,
            environmentId = envId,
            isPinned = !obj.optString("pinnedAt", "").isNullOrBlank(),
            isArchived = !obj.optString("archivedAt", "").isNullOrBlank(),
            isOwnedByMe = obj.optString("kind", "user").lowercase() != "worker",
            lastMessagePreview = obj.optString("latestAnswerExcerpt", ""),
            updatedEpochMs = updatedMs,
        )
    }

    private fun parseDecisionItem(
        environmentId: String,
        envName: String,
        obj: JSONObject,
        nowMs: Long,
    ): Pair<InboxItem, InboxResolutionMeta>? {
        val itemId = obj.optString("id", "").trim()
        if (itemId.isEmpty()) return null
        val source = obj.optString("source", "pending_request").lowercase()
        val rawKind = obj.optString("kind", "").lowercase()
        val fromObj = obj.optJSONObject("from")
        val dockObj = obj.optJSONObject("dock")
        val pendingObj = obj.optJSONObject("pending")
        val rawThreadId = pendingObj?.optString("threadId", "").orEmpty().trim()
            .ifEmpty { dockObj?.optString("threadId", "").orEmpty().trim() }
            .ifEmpty { fromObj?.optString("threadId", "").orEmpty().trim() }
        val requestId = pendingObj?.optString("requestId", "").orEmpty().trim()
            .ifEmpty { dockObj?.optString("requestId", "").orEmpty().trim() }
            .ifEmpty { itemId }

        val questionsArr = pendingObj?.optJSONArray("questions")
        val firstQuestion = questionsArr?.optJSONObject(0)
        val firstQuestionId = firstQuestion?.optString("id", "")?.trim()?.takeIf { it.isNotEmpty() }
        val hasApproval = pendingObj?.optJSONObject("approval") != null

        val kind = when {
            rawKind == "approval" || hasApproval -> InboxItemKind.APPROVAL
            rawKind == "question" || firstQuestion != null -> InboxItemKind.QUESTION
            source == "decision" || rawKind == "decision" -> InboxItemKind.DECISION
            else -> InboxItemKind.APPROVAL
        }

        val options = buildList {
            val topOptions = obj.optJSONArray("options")
            if (topOptions != null) {
                for (i in 0 until topOptions.length()) {
                    val o = topOptions.optJSONObject(i) ?: continue
                    val id = o.optString("id", "").trim()
                    val label = o.optString("label", "").trim().ifEmpty { id }
                    if (id.isNotEmpty() || label.isNotEmpty()) add(id.ifEmpty { label } to label)
                }
            }
            if (isEmpty()) {
                val qOpts = firstQuestion?.optJSONArray("options")
                if (qOpts != null) {
                    for (i in 0 until qOpts.length()) {
                        val o = qOpts.optJSONObject(i) ?: continue
                        val value = o.optString("value", "").trim()
                        val label = o.optString("label", "").trim().ifEmpty { value }
                        if (label.isNotEmpty()) add(value.ifEmpty { label } to label)
                    }
                }
            }
        }

        val title = obj.optString("title", "").trim().ifEmpty {
            fromObj?.optString("threadTitle", "").orEmpty().trim().ifEmpty { "Attention needed" }
        }
        val summary = obj.optString("context", "").trim().ifEmpty {
            pendingObj?.optJSONObject("approval")?.optString("prompt", "").orEmpty().trim()
        }.ifEmpty {
            firstQuestion?.optString("question", "").orEmpty().trim()
        }.ifEmpty {
            "Action required on $envName"
        }
        val updatedRaw = obj.optString("updatedAt", "").ifBlank { obj.optString("createdAt", "") }
        val tsMs = LiveGoatCoreClientProjections.parseRfc3339Ms(updatedRaw) ?: nowMs
        val scopedThreadId = if (rawThreadId.isNotEmpty()) {
            HostScopedThreadId.format(environmentId, rawThreadId)
        } else {
            HostScopedThreadId.format(environmentId, itemId)
        }

        val inboxItem = InboxItem(
            id = itemId,
            threadId = scopedThreadId,
            title = title,
            summary = summary,
            environmentName = envName,
            kind = kind,
            createdRelativeLabel = LiveGoatCoreClientProjections.formatRelativeTime(tsMs, nowMs),
            requiresAction = true,
            bucket = InboxBucket.NEEDS_YOU,
            isRead = false,
        )
        val meta = InboxResolutionMeta(
            itemId = itemId,
            environmentId = environmentId,
            threadId = rawThreadId,
            requestId = requestId,
            source = source,
            firstQuestionId = firstQuestionId,
            options = options,
        )
        return inboxItem to meta
    }

    private fun collectJsonObjects(arr: JSONArray): List<JSONObject> = buildList(arr.length()) {
        for (i in 0 until arr.length()) arr.optJSONObject(i)?.let(::add)
    }
}
