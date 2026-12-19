package si.goat.mobile.features.agentawareness

import si.goat.mobile.core.CoreActionResult
import si.goat.mobile.core.CoreValueResult
import si.goat.mobile.core.ForceStopResult
import si.goat.mobile.core.ThreadAgentAwarenessSnapshot
import si.goat.mobile.core.Wave12GAgentCoreCalls

/**
 * Adapter implementing [AgentAwarenessRepository] over [Wave12GAgentCoreCalls].
 * Fails closed when the underlying core client is not attached.
 */
class CoreAgentAwarenessRepository(
    private val coreClient: Wave12GAgentCoreCalls,
    private val parentThreadId: String = "",
) : AgentAwarenessRepository {
    override suspend fun mentionCandidates(query: MentionQuery): List<TriggerCandidate> =
        when (val result = coreClient.loadAgentMentionCandidates(query)) {
            is CoreValueResult.Success -> result.value
            is CoreValueResult.Failure -> emptyList()
        }

    override suspend fun skillCandidates(query: String): List<TriggerCandidate> =
        when (val result = coreClient.loadAgentSkillCandidates(query)) {
            is CoreValueResult.Success -> result.value
            is CoreValueResult.Failure -> emptyList()
        }

    override suspend fun pullRequestCandidates(query: String): List<PullRequestCandidate> =
        when (val result = coreClient.loadAgentPullRequestCandidates(query)) {
            is CoreValueResult.Success -> result.value
            is CoreValueResult.Failure -> emptyList()
        }

    override suspend fun interruptThread(threadId: String): Result<Unit> =
        when (val result = coreClient.interruptAgentThread(threadId)) {
            CoreActionResult.Accepted -> Result.success(Unit)
            is CoreActionResult.QueuedOffline -> Result.success(Unit)
            is CoreActionResult.Unavailable -> Result.failure(IllegalStateException(result.reason))
            is CoreActionResult.Rejected -> Result.failure(IllegalStateException(result.message))
        }

    override suspend fun forceStop(runId: String): Result<Unit> =
        forceStopWithOutcome(threadId = parentThreadId.ifEmpty { runId }, runId = runId).map { Unit }

    /** Structured force-stop outcome (`stopped`, `releasing`, `shared` + count). ThreadDetailScreen.tsx:624-638. */
    suspend fun forceStopWithOutcome(threadId: String, runId: String? = null): Result<ForceStopResult> =
        when (val result = coreClient.forceStopAgentRun(threadId, runId)) {
            is CoreValueResult.Success -> Result.success(result.value)
            is CoreValueResult.Failure -> Result.failure(IllegalStateException(result.message))
        }

    /** Subagent roster, background tasks, stop state, and queued count for a thread. */
    suspend fun loadThreadAwareness(threadId: String): Result<ThreadAgentAwarenessSnapshot> =
        when (val result = coreClient.loadThreadAgentAwareness(threadId)) {
            is CoreValueResult.Success -> Result.success(result.value)
            is CoreValueResult.Failure -> Result.failure(IllegalStateException(result.message))
        }
}
