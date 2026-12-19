package si.goat.mobile.core

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

internal data class ParsedThreadPage(
    val items: List<ThreadFeedItem>,
    val maxSeq: Long,
)

/**
 * Pure JSON & Rust-DTO projection helpers translating `M1-INT` shell cards, `ThreadSessionHandle`
 * activity items, `goat2-contracts` HostFrame RPC responses (`Page.lines` / `LogLine`), and Rust
 * `ComposerOutboxHandle` entries into Android UI models.
 */
internal object LiveGoatCoreClientProjections {

    fun projectShellCards(
        cards: List<NativeShellCardRecord>,
        hostsById: Map<String, HostConnectionSummary>,
        nowMs: Long = System.currentTimeMillis(),
    ): List<ThreadSummary> = cards
        .sortedByDescending { it.sortTsMs }
        .map { card ->
            val envName = hostsById[card.environmentId]?.name ?: card.environmentId.ifBlank { "Host" }
            val statusLower = card.status.lowercase()
            ThreadSummary(
                id = HostScopedThreadId.format(card.environmentId, card.threadId),
                title = card.title.ifBlank { "Untitled thread" },
                projectName = card.projectId.ifBlank { "default" },
                environmentName = envName,
                updatedRelativeLabel = formatRelativeTime(card.sortTsMs, nowMs),
                unreadCount = card.unreadCount.coerceAtLeast(0),
                needsAttention = statusLower == "needs_you" || statusLower == "approval",
                isRunning = statusLower == "running" || statusLower == "working",
                environmentId = card.environmentId,
                isOwnedByMe = card.owned,
                lastMessagePreview = card.subtitle,
                updatedEpochMs = card.sortTsMs,
            )
        }

    fun projectActivityItems(
        records: List<NativeActivityItemRecord>,
        hostsById: Map<String, HostConnectionSummary>,
        nowMs: Long = System.currentTimeMillis(),
    ): List<InboxItem> = records
        .sortedByDescending { it.lastActivityAtMs }
        .map { rec ->
            val envName = hostsById[rec.environmentId]?.name ?: rec.environmentId.ifBlank { "Host" }
            val scopedThreadId = HostScopedThreadId.format(rec.environmentId, rec.itemId)
            InboxItem(
                id = rec.itemId,
                threadId = scopedThreadId,
                title = rec.title.ifBlank { "Attention needed" },
                summary = if (rec.requiresAction) "Action required on $envName" else envName,
                environmentName = envName,
                kind = rec.kind,
                createdRelativeLabel = formatRelativeTime(rec.lastActivityAtMs, nowMs),
                requiresAction = rec.requiresAction,
                bucket = rec.bucket,
                isRead = !rec.isUnread,
            )
        }

    fun parseThreadPage(rawJson: String): ParsedThreadPage {
        val root = runCatching { JSONObject(rawJson) }.getOrNull()
            ?: return ParsedThreadPage(emptyList(), 0L)
        // HostFrame::Page returns `lines: Vec<LogLine>`; also accept legacy `items`/`messages`.
        val array = root.optJSONArray("lines")
            ?: root.optJSONArray("items")
            ?: root.optJSONObject("page")?.optJSONArray("lines")
            ?: root.optJSONObject("page")?.optJSONArray("items")
            ?: root.optJSONArray("messages")
            ?: return ParsedThreadPage(emptyList(), 0L)
        val result = ArrayList<ThreadFeedItem>(array.length())
        var maxSeq = 0L
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            val seq = obj.optLong("seq", 0L)
            if (seq > maxSeq) maxSeq = seq
            parseFeedItem(obj, i)?.let(result::add)
        }
        return ParsedThreadPage(items = result, maxSeq = maxSeq)
    }

    private fun parseFeedItem(obj: JSONObject, index: Int): ThreadFeedItem? {
        val seq = obj.optLong("seq", 0L)
        val id = obj.optString("id", "").ifBlank {
            obj.optString("itemId", "").ifBlank {
                obj.optString("requestId", "").ifBlank {
                    if (seq > 0L) "seq-$seq" else "item-$index"
                }
            }
        }
        val rawKind = (obj.optString("type", "").ifBlank { obj.optString("kind", "") })
            .ifBlank { obj.optString("role", "assistant") }
            .lowercase()
        val kind = when {
            rawKind.contains("input") || rawKind.contains("user") -> ThreadMessageKind.USER
            rawKind.contains("tool") -> ThreadMessageKind.TOOL
            rawKind.contains("approval") || rawKind.contains("permission") || rawKind == "request.opened" ->
                ThreadMessageKind.APPROVAL
            rawKind.contains("ask") || rawKind.contains("question") -> ThreadMessageKind.ASK
            rawKind.contains("diff") -> ThreadMessageKind.DIFF
            rawKind.contains("system") -> ThreadMessageKind.SYSTEM
            else -> ThreadMessageKind.ASSISTANT
        }
        val author = obj.optString("author", "").ifBlank {
            when (kind) {
                ThreadMessageKind.USER -> "You"
                ThreadMessageKind.SYSTEM -> "System"
                ThreadMessageKind.TOOL -> obj.optString("toolName", "Tool")
                else -> obj.optString("model", "Assistant")
            }
        }
        val body = obj.optString("text", "").ifBlank {
            obj.optString("body", "").ifBlank {
                obj.optString("content", "").ifBlank { obj.optString("summary", "") }
            }
        }
        val tsMs = obj.optLong("createdAtMs", obj.optLong("updatedAtMs", 0L))
        val timestampLabel = obj.optString("timestampLabel", "").ifBlank {
            if (tsMs > 0L) formatRelativeTime(tsMs) else "now"
        }

        val toolCall = if (kind == ThreadMessageKind.TOOL) {
            val statusStr = obj.optString("status", "succeeded").lowercase()
            ToolCallPayload(
                toolName = obj.optString("toolName", "tool"),
                commandOrPath = obj.optString("command", obj.optString("path", "")),
                summary = obj.optString("summary", body),
                outputPreview = obj.optString("output", ""),
                status = when (statusStr) {
                    "running", "in_progress" -> ToolCallStatus.RUNNING
                    "failed", "error" -> ToolCallStatus.FAILED
                    else -> ToolCallStatus.SUCCEEDED
                },
                durationLabel = obj.optString("durationLabel", ""),
            )
        } else {
            null
        }

        val approval = if (kind == ThreadMessageKind.APPROVAL) {
            val decision = when (obj.optString("outcome", obj.optString("decision", "")).lowercase()) {
                "accept", "approve", "approved" -> InlineDecisionState.APPROVED
                "decline", "deny", "denied", "reject" -> InlineDecisionState.DENIED
                else -> InlineDecisionState.PENDING
            }
            InlineApprovalPayload(
                approvalId = obj.optString("requestId", id),
                title = obj.optString("title", "Approval requested"),
                command = obj.optString("command", body),
                riskLabel = obj.optString("risk", "Review required"),
                decisionState = decision,
            )
        } else {
            null
        }

        val ask = if (kind == ThreadMessageKind.ASK) {
            InlineAskPayload(
                askId = obj.optString("requestId", id),
                question = obj.optString("question", body),
                options = parseStringList(obj.optJSONArray("options")),
                selectedAnswer = obj.optString("answer", "").ifBlank { null },
            )
        } else {
            null
        }

        return ThreadFeedItem(
            id = id,
            kind = kind,
            authorLabel = author,
            body = body,
            timestampLabel = timestampLabel,
            isStreaming = obj.optBoolean("isStreaming", false),
            toolCall = toolCall,
            approval = approval,
            ask = ask,
        )
    }

    fun parseBotsList(rawJson: String, environmentName: String): List<BotSummary> {
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return emptyList()
        val botsArr = root.optJSONArray("bots")
            ?: root.optJSONObject("result")?.optJSONArray("bots")
            ?: return emptyList()
        return buildList {
            for (i in 0 until botsArr.length()) {
                val b = botsArr.optJSONObject(i) ?: continue
                val id = b.optString("id", "").ifBlank { b.optString("botId", "bot-$i") }
                val name = b.optString("name", "").ifBlank { id }
                val rawStatus = b.optString("status", "online").lowercase()
                val status = when {
                    rawStatus.contains("run") || rawStatus.contains("work") -> BotRunStatus.RUNNING
                    rawStatus.contains("attention") || rawStatus.contains("approval") -> BotRunStatus.NEEDS_ATTENTION
                    rawStatus.contains("idle") -> BotRunStatus.IDLE
                    rawStatus.contains("off") -> BotRunStatus.OFFLINE
                    else -> BotRunStatus.ONLINE
                }
                add(
                    BotSummary(
                        id = id,
                        name = name,
                        environmentName = environmentName,
                        status = status,
                        statusDetail = b.optString("statusDetail", rawStatus.replaceFirstChar { it.uppercaseChar() }),
                        activeThreadCount = b.optInt("activeThreadCount", 0),
                        isOwnedByMe = b.optBoolean("ownedByMe", true),
                        roleSummary = b.optString("description", b.optString("role", "")),
                        defaultModelLabel = b.optString("defaultModel", "Auto"),
                    ),
                )
            }
        }
    }

    fun projectOutboxItems(
        entries: List<NativeOutboxEntryRecord>,
        environmentId: String,
        rawThreadId: String,
    ): List<OutboxMessageItem> = entries
        .filter {
            it.kind == NativeOutboxKind.THREAD_MESSAGE &&
                it.environmentId == environmentId &&
                it.threadId == rawThreadId
        }
        .map { entry ->
            val payload = runCatching { JSONObject(entry.payloadJson) }.getOrNull()
            val text = payload?.optString("text", "") ?: ""
            val scopedThreadId = HostScopedThreadId.format(entry.environmentId, entry.threadId)
            OutboxMessageItem(
                id = entry.entryId,
                threadId = scopedThreadId,
                text = text,
                status = entry.status,
                errorReason = entry.lastError,
                createdRelativeLabel = "now",
            )
        }

    fun mapComposerModeToInputMode(rawMode: String): String = when (rawMode.trim().lowercase()) {
        "steer" -> "steer"
        "collect" -> "collect"
        "interrupt" -> "interrupt"
        else -> "followup"
    }

    fun parseSnoozeDurationMs(label: String): Long {
        val clean = label.trim().lowercase()
        val num = Regex("\\d+").find(clean)?.value?.toLongOrNull() ?: 1L
        return when {
            clean.contains("min") || clean.endsWith("m") -> num.coerceIn(1L, 1440L) * 60_000L
            clean.contains("day") || clean.endsWith("d") -> num.coerceIn(1L, 30L) * 86_400_000L
            clean.contains("tomorrow") -> 86_400_000L
            else -> num.coerceIn(1L, 168L) * 3_600_000L
        }
    }

    /** API-24-safe RFC 3339 UTC formatter matching `ClientFrame::SnoozeThread.snoozed_until`. */
    fun formatRfc3339Utc(epochMs: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }
        return fmt.format(Date(epochMs))
    }

    fun parseStringList(arr: JSONArray?): List<String> {
        if (arr == null) return emptyList()
        return buildList(arr.length()) {
            for (i in 0 until arr.length()) {
                val value = arr.optString(i, "").trim()
                if (value.isNotEmpty()) add(value)
            }
        }
    }

    fun formatRelativeTime(epochMs: Long, nowMs: Long = System.currentTimeMillis()): String {
        if (epochMs <= 0L) return "now"
        val deltaSec = ((nowMs - epochMs) / 1000L).coerceAtLeast(0L)
        return when {
            deltaSec < 60L -> "now"
            deltaSec < 3600L -> "${deltaSec / 60L}m"
            deltaSec < 86_400L -> "${deltaSec / 3600L}h"
            else -> "${deltaSec / 86_400L}d"
        }
    }
}
