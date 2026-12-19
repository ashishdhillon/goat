package si.goat.mobile.features.newtask

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import si.goat.mobile.core.NewTaskProjectRef
import si.goat.mobile.navigation.GoatThreadRef

/** Review finding 3: a checkout (and the send) finishes and records its result whatever happens to the screen. */
@OptIn(ExperimentalCoroutinesApi::class)
class NewTaskOperationLifetimeTest {
    private val store = NewTaskFlowStore()

    @Test
    fun aCheckoutRunsInTheControllersScopeAndRecordsItsResult() = runTest(UnconfinedTestDispatcher()) {
        val client = DelayedNewTaskClient().apply { holdCheckout = true }
        val flowScope = CoroutineScope(coroutineContext + Job())
        val controller = NewTaskDraftController(client, store, flowScope)
        val project = client.newTaskCatalog.value.project(NewTaskProjectRef("host-mac-lan", "goat"))!!
        controller.ensureLoaded("r1", project)
        val main = store.get("r1").availableBranches.first { it.name == "main" }
        controller.checkoutBranch("r1", project, main)
        assertTrue(controller.isCheckingOut("r1"))
        controller.checkoutBranch("r1", project, main)
        assertEquals(1, client.checkoutRequests)
        client.releaseCheckout()
        assertEquals(BranchCheckout.Done("main"), store.get("r1").branchCheckout)
        assertEquals("main", store.get("r1").selectedBranch)
        assertEquals(false, controller.isCheckingOut("r1"))
        flowScope.cancel()
    }

    @Test
    fun aSendRecordsTheStartedThreadForTheScreenToOpen() = runTest(UnconfinedTestDispatcher()) {
        val client = DelayedNewTaskClient()
        val flowScope = CoroutineScope(coroutineContext + Job())
        val controller = NewTaskDraftController(client, store, flowScope)
        val project = client.newTaskCatalog.value.project(NewTaskProjectRef("host-mac-lan", "goat"))!!
        controller.ensureLoaded("r1", project)
        controller.setText("r1", "hello")
        controller.send("r1", project)
        val started = store.get("r1").startResult as NewTaskStartOutcome.Started
        assertEquals("host-mac-lan", started.thread.environmentId)
        assertEquals(false, store.get("r1").submitting)
        controller.finishStart("r1")
        assertTrue("r1" !in store.all.value)
        assertEquals(GoatThreadRef("host-mac-lan", started.thread.threadId), started.thread)
        flowScope.cancel()
    }
}
