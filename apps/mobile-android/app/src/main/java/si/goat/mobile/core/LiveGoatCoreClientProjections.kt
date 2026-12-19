package si.goat.mobile.core

import org.json.JSONArray
import org.json.JSONObject

/**
 * Pure JSON & Rust-DTO projection helpers translating `M1-INT` shell cards, `goat2-contracts`
 * HostFrame RPC responses, and Rust `ComposerOutboxHandle` entries into Android UI models.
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

    fun parseThreadPageItems(rawJson: String): List<ThreadFeedItem> {
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return emptyList()
        val array = root.optJSONArray("items")
            ?: root.optJSONObject("page")?.optJSONArray("items")
            ?: root.optJSONArray("messages")
            ?: return emptyList()
        val result = ArrayList<ThreadFeedItem>(array.length())
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            result.add(parseFeedItem(obj, i))
        }
        return result
    }

    private fun parseFeedItem(obj: JSONObject, index: Int): ThreadFeedItem {
        val id = obj.optString("id", "").ifBlank {
            obj.optString("itemId", "item-$index")
        }
        val rawKind = (obj.optString("kind", "").ifBlank { obj.optString("type", "") })
            .ifBlank { obj.optString("role", "assistant") }
            .lowercase()
        val kind = when {
            rawKind.contains("user") -> ThreadMessageKind.USER
            rawKind.contains("tool") -> ThreadMessageKind.TOOL
            rawKind.contains("approval") || rawKind.contains("permission") -> ThreadMessageKind.APPROVAL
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
            obj.optString("body", "").ifBlank { obj.optString("content", "") }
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
            val decision = when (obj.optString("decision", "").lowercase()) {
                "approve", "approved" -> InlineDecisionState.APPROVED
                "deny", "denied", "reject" -> InlineDecisionState.DENIED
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
            val optionsArr = obj.optJSONArray("options")
            val options = buildList {
                if (optionsArr != null) {
                    for (j in 0 until optionsArr.length()) {
                        val opt = optionsArr.optString(j, "").trim()
                        if (opt.isNotEmpty()) add(opt)
                    }
                }
            }
            InlineAskPayload(
                askId = obj.optString("requestId", id),
                question = obj.optString("question", body),
                options = options,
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

    fun parseBotsList(
        rawJson: String,
        environmentName: String,
    ): List<BotSummary> {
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

    fun parseInboxItems(
        rawJson: String,
        environmentId: String,
        environmentName: String,
    ): List<InboxItem> {
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return emptyList()
        val arr = root.optJSONArray("items")
            ?: root.optJSONArray("entries")
            ?: return emptyList()
        return buildList {
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("requestId", "").ifBlank {
                    obj.optString("id", "inbox-$i")
                }
                val rawThreadId = obj.optString("threadId", id)
                val scopedThreadId = HostScopedThreadId.format(environmentId, rawThreadId)
                val kindStr = obj.optString("kind", obj.optString("type", "")).lowercase()
                val kind = when {
                    kindStr.contains("approval") -> InboxItemKind.APPROVAL
                    kindStr.contains("decision") -> InboxItemKind.DECISION
                    kindStr.contains("question") || kindStr.contains("ask") -> InboxItemKind.QUESTION
                    kindStr.contains("fail") || kindStr.contains("error") -> InboxItemKind.FAILURE
                    kindStr.contains("run") -> InboxItemKind.RUN_ACTIVE
                    kindStr.contains("mention") -> InboxItemKind.MENTION
                    else -> InboxItemKind.RUN_DONE
                }
                val requiresAction = obj.optBoolean(
                    "requiresAction",
                    kind == InboxItemKind.APPROVAL || kind == InboxItemKind.DECISION || kind == InboxItemKind.QUESTION,
                )
                val bucket = when {
                    obj.has("snoozedUntilMs") && !obj.isNull("snoozedUntilMs") -> InboxBucket.SNOOZED
                    requiresAction -> InboxBucket.NEEDS_YOU
                    kind == InboxItemKind.RUN_ACTIVE -> InboxBucket.RUNNING
                    else -> InboxBucket.UNREAD_DONE
                }
                val options = parseStringList(obj.optJSONArray("options"))
                add(
                    InboxItem(
                        id = id,
                        threadId = scopedThreadId,
                        title = obj.optString("title", "Attention needed"),
                        summary = obj.optString("summary", obj.optString("body", "")),
                        environmentName = environmentName,
                        kind = kind,
                        createdRelativeLabel = formatRelativeTime(obj.optLong("updatedAtMs", System.currentTimeMillis())),
                        requiresAction = requiresAction,
                        bucket = bucket,
                        isRead = obj.optBoolean("isRead", false),
                        questionPrompt = obj.optString("question", "").ifBlank { null },
                        answerOptions = options,
                        commandPreview = obj.optString("command", "").ifBlank { null },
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
        .filter { it.environmentId == environmentId && it.threadId == rawThreadId }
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
