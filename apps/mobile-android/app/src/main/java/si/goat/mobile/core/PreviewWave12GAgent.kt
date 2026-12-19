package si.goat.mobile.core

import si.goat.mobile.features.agentawareness.BackgroundTask
import si.goat.mobile.features.agentawareness.MentionQuery
import si.goat.mobile.features.agentawareness.PreviewAgentAwarenessRepository
import si.goat.mobile.features.agentawareness.PullRequestCandidate
import si.goat.mobile.features.agentawareness.RunStopState
import si.goat.mobile.features.agentawareness.StopHeldTurnOutcome
import si.goat.mobile.features.agentawareness.SubagentEntry
import si.goat.mobile.features.agentawareness.SubagentStatus
import si.goat.mobile.features.agentawareness.TriggerCandidate
import si.goat.mobile.features.agentawareness.TurnRun

/**
 * Preview/Demo implementation of [Wave12GAgentCoreCalls] backed by
 * [PreviewAgentAwarenessRepository] sample data. Never used in live production builds.
 */
internal class PreviewWave12GAgent(
    private val previewRepository: PreviewAgentAwarenessRepository = PreviewAgentAwarenessRepository(),
) : Wave12GAgentCoreCalls {
    override suspend fun loadAgentMentionCandidates(query: MentionQuery): CoreValueResult<List<TriggerCandidate>> =
        CoreValueResult.Success(previewRepository.mentionCandidates(query))

    override suspend fun loadAgentSkillCandidates(query: String): CoreValueResult<List<TriggerCandidate>> =
        CoreValueResult.Success(previewRepository.skillCandidates(query))

    override suspend fun loadAgentPullRequestCandidates(query: String): CoreValueResult<List<PullRequestCandidate>> =
        CoreValueResult.Success(previewRepository.pullRequestCandidates(query))

    override suspend fun interruptAgentThread(threadId: String): CoreActionResult =
        previewRepository.interruptThread(threadId).fold(
            onSuccess = { CoreActionResult.Accepted },
            onFailure = { CoreActionResult.Rejected(it.message ?: "Could not stop thread.") },
        )

    override suspend fun interruptAgentSubagent(threadId: String, subagentId: String): CoreActionResult =
        previewRepository.interruptSubagent(threadId, subagentId).fold(
            onSuccess = { CoreActionResult.Accepted },
            onFailure = { CoreActionResult.Rejected(it.message ?: "Could not stop agent") },
        )

    override suspend fun stopAgentWorkflow(threadId: String, subagentId: String): CoreActionResult =
        previewRepository.stopWorkflow(threadId, subagentId).fold(
            onSuccess = { CoreActionResult.Accepted },
            onFailure = { CoreActionResult.Rejected(it.message ?: "Could not stop workflow") },
        )

    override suspend fun stopHeldAgentTurn(threadId: String, nativeTurnId: String): CoreValueResult<StopHeldTurnOutcome> =
        previewRepository.stopHeldTurn(threadId, nativeTurnId).fold(
            onSuccess = { CoreValueResult.Success(it) },
            onFailure = { CoreValueResult.Failure(it.message ?: "Could not stop the Codex turn") },
        )

    override suspend fun forceStopAgentRun(threadId: String, runId: String?): CoreValueResult<ForceStopResult> =
        previewRepository.forceStop(runId ?: threadId).fold(
            onSuccess = { CoreValueResult.Success(it) },
            onFailure = { CoreValueResult.Failure(it.message ?: "Could not force stop the agent") },
        )

    override suspend fun loadThreadAgentAwareness(threadId: String): CoreValueResult<ThreadAgentAwarenessSnapshot> =
        CoreValueResult.Success(
            ThreadAgentAwarenessSnapshot(
                threadId = threadId,
                runs = listOf(
                    TurnRun(
                        id = "run-preview-1",
                        ordinal = 1,
                        startedAtMs = 1_700_000_000_000L,
                        active = true,
                    ),
                ),
                subagents = listOf(
                    SubagentEntry(
                        id = "subagent-review",
                        label = "Code reviewer",
                        runId = "run-preview-1",
                        status = SubagentStatus.RUNNING,
                        startedAtMs = 1_700_000_001_000L,
                        updatedAtMs = 1_700_000_010_000L,
                        childThreadId = "thread-child-review",
                    ),
                    SubagentEntry(
                        id = "subagent-tests",
                        label = "Test runner",
                        runId = "run-preview-1",
                        status = SubagentStatus.COMPLETED,
                        startedAtMs = 1_700_000_000_500L,
                        updatedAtMs = 1_700_000_008_000L,
                        childThreadId = "thread-child-tests",
                    ),
                ),
                backgroundTasks = listOf(
                    BackgroundTask(
                        id = "bg-review",
                        label = "Code reviewer",
                        kind = "subagent",
                        childThreadId = "thread-child-review",
                        waiting = false,
                    ),
                ),
                runStop = RunStopState(
                    runId = "run-preview-1",
                    unresponsive = false,
                    forceStopSupported = true,
                ),
                parentBusy = true,
                canOperate = true,
                queuedCount = 0,
            ),
        )
}
