package si.goat.mobile.features.reviewdecisions

import si.goat.mobile.core.CoreActionResult
import si.goat.mobile.core.CoreValueResult
import si.goat.mobile.core.LiveDecisionInboxSnapshot
import si.goat.mobile.core.ThreadReviewSection
import si.goat.mobile.core.Wave12GReviewCoreCalls

/**
 * Adapter implementing [ReviewDecisionsRepository] over [Wave12GReviewCoreCalls].
 * Fails closed when the underlying core client is not attached.
 */
class CoreReviewDecisionsRepository(
    private val coreClient: Wave12GReviewCoreCalls,
) : ReviewDecisionsRepository {
    override suspend fun loadDecisions(query: DecisionHistoryQuery): Result<DecisionHistoryPage> =
        coreClient.loadDecisionHistory(query).toResult()

    /** Paired environments available for the Settings Decision inbox filter. */
    suspend fun loadEnvironments(): Result<List<DecisionEnvironment>> =
        coreClient.loadDecisionHistoryEnvironments().toResult()

    /** Pending items for the live `Decisions` route (DecisionsRouteScreen.tsx). */
    suspend fun loadLiveDecisionInbox(): Result<LiveDecisionInboxSnapshot> =
        coreClient.loadLiveDecisionInbox().toResult()

    suspend fun answerLiveDecision(
        environmentId: String,
        decisionId: String,
        answer: String,
    ): Result<Unit> = coreClient.answerLiveDecision(environmentId, decisionId, answer).toResult()

    suspend fun respondLiveApproval(
        environmentId: String,
        threadId: String,
        requestId: String,
        decision: String,
    ): Result<Unit> = coreClient.respondLiveApproval(environmentId, threadId, requestId, decision).toResult()

    suspend fun submitLiveUserInput(
        environmentId: String,
        threadId: String,
        requestId: String,
        answers: Map<String, String>,
    ): Result<Unit> = coreClient.submitLiveUserInput(environmentId, threadId, requestId, answers).toResult()

    suspend fun loadThreadReviewSections(
        environmentId: String,
        threadId: String,
    ): Result<List<ThreadReviewSection>> = coreClient.loadThreadReviewSections(environmentId, threadId).toResult()
}

private fun <T> CoreValueResult<T>.toResult(): Result<T> = when (this) {
    is CoreValueResult.Success -> Result.success(value)
    is CoreValueResult.Failure -> Result.failure(IllegalStateException(message))
}

private fun CoreActionResult.toResult(): Result<Unit> = when (this) {
    CoreActionResult.Accepted -> Result.success(Unit)
    is CoreActionResult.QueuedOffline -> Result.success(Unit)
    is CoreActionResult.Unavailable -> Result.failure(IllegalStateException(reason))
    is CoreActionResult.Rejected -> Result.failure(IllegalStateException(message))
}
