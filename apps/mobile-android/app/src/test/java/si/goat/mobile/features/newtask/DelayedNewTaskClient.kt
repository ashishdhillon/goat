package si.goat.mobile.features.newtask

import kotlinx.coroutines.CompletableDeferred
import si.goat.mobile.core.CoreValueResult
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.NewTaskModelCatalog
import si.goat.mobile.core.NewTaskStartRequest
import si.goat.mobile.core.NewTaskStarted
import si.goat.mobile.core.PreviewGoatCoreClient

/**
 * The preview client with host calls the test can hold: a held model load waits until [releaseModels], and
 * every call is counted, so a test can prove a request was or was not made.
 */
internal class DelayedNewTaskClient(
    private val base: PreviewGoatCoreClient = PreviewGoatCoreClient(),
) : GoatCoreClient by base {
    var holdModels = false
    var modelRequests = 0
    var startRequests = mutableListOf<NewTaskStartRequest>()
    private var pendingModels = CompletableDeferred<Unit>()

    fun releaseModels() {
        pendingModels.complete(Unit)
        pendingModels = CompletableDeferred()
    }

    override suspend fun loadNewTaskModels(environmentId: String, projectId: String): CoreValueResult<NewTaskModelCatalog> {
        modelRequests++
        if (holdModels) pendingModels.await()
        return base.loadNewTaskModels(environmentId, projectId)
    }

    override suspend fun startNewTask(request: NewTaskStartRequest): CoreValueResult<NewTaskStarted> {
        startRequests += request
        return base.startNewTask(request)
    }
}
