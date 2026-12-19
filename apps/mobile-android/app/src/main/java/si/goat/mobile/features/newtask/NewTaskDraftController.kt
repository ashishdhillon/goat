package si.goat.mobile.features.newtask

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import si.goat.mobile.core.AttachmentKind
import si.goat.mobile.core.ComposerAttachment
import si.goat.mobile.core.ComposerSelection
import si.goat.mobile.core.CoreValueResult
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.NewTaskBranch
import si.goat.mobile.core.NewTaskProject
import si.goat.mobile.core.NewTaskProjectRef
import si.goat.mobile.core.NewTaskStartRequest
import si.goat.mobile.core.NewTaskWorkspaceMode
import si.goat.mobile.navigation.GoatThreadRef

/** How a send ended: the new thread, a refusal to show, or nothing to do (blocked or empty). */
sealed interface NewTaskStartOutcome {
    data class Started(val thread: GoatThreadRef) : NewTaskStartOutcome
    data class Refused(val title: String, val message: String) : NewTaskStartOutcome
    data object Ignored : NewTaskStartOutcome
}

/** The draft's host work (RN new-task-flow-provider.tsx): models, branches, checkout and the start. */
class NewTaskDraftController(
    private val coreClient: GoatCoreClient,
    private val store: NewTaskFlowStore,
    private val scope: CoroutineScope,
) {
    /**
     * Loads the models and branches of [project] (RN loadBranches on project change). A load already running or
     * done for this project is kept; an idle, failed or abandoned one (its scope ended) is requested again.
     */
    fun ensureLoaded(requestId: String, project: NewTaskProject) {
        val state = store.get(requestId)
        if (!isSettled(state.modelsFor, state.models, project, modelsKey(requestId))) loadModels(requestId, project.ref)
        if (project.isGitRepo && !isSettled(state.branchesFor, state.branches, project, branchesKey(requestId))) {
            loadBranches(requestId, project.ref)
        }
    }

    private fun isSettled(loadedFor: NewTaskProjectRef?, load: NewTaskLoad<*>, project: NewTaskProject, key: String): Boolean =
        loadedFor == project.ref && (load is NewTaskLoad.Loaded || (load is NewTaskLoad.Loading && store.isRunning(key)))

    fun loadModels(requestId: String, ref: NewTaskProjectRef) {
        store.update(requestId) { it.copy(models = NewTaskLoad.Loading, modelsFor = ref) }
        store.track(modelsKey(requestId), scope.launch {
            val result = coreClient.loadNewTaskModels(ref.environmentId, ref.projectId)
            store.update(requestId) { state ->
                if (state.modelsFor != ref) return@update state
                when (result) {
                    is CoreValueResult.Failure -> {
                        val notice = state.pendingNotice
                        state.copy(
                            models = NewTaskLoad.Failed(result.message),
                            pendingNotice = notice?.copy(provider = null, model = null, modelUnavailable = notice.provider != null),
                        )
                    }
                    is CoreValueResult.Success -> {
                        val models = result.value.models
                        val kept = state.selection?.takeIf { selection -> models.any { it.id == selection.modelId } }
                        val fallback = kept ?: result.value.defaultSelection ?: models.firstOrNull()?.defaultSelection()
                        val notice = state.pendingNotice
                        val linked = notice?.provider?.let { resolveLinkedModel(models, it, notice.model) }
                        state.copy(
                            models = NewTaskLoad.Loaded(models),
                            selection = linked?.selection ?: fallback,
                            pendingNotice = if (linked == null) {
                                notice
                            } else {
                                notice?.copy(provider = null, model = null, modelUnavailable = !linked.exact)
                            },
                        )
                    }
                }
            }
        })
    }

    fun loadBranches(requestId: String, ref: NewTaskProjectRef) {
        store.update(requestId) { it.copy(branches = NewTaskLoad.Loading, branchesFor = ref) }
        store.track(branchesKey(requestId), scope.launch {
            val result = coreClient.loadNewTaskBranches(ref.environmentId, ref.projectId, query = "")
            store.update(requestId) { state ->
                if (state.branchesFor != ref) return@update state
                when (result) {
                    is CoreValueResult.Failure -> state.copy(branches = NewTaskLoad.Failed(result.message))
                    is CoreValueResult.Success -> state.copy(branches = NewTaskLoad.Loaded(result.value))
                }
            }
        })
    }

    private fun modelsKey(requestId: String) = "models:$requestId"

    private fun branchesKey(requestId: String) = "branches:$requestId"

    /** RN setWorkspaceMode (new-task-flow-provider.tsx): Local follows the current checkout; a worktree keeps the branch. */
    fun setWorkspaceMode(requestId: String, mode: NewTaskWorkspaceMode) {
        store.update(requestId) {
            if (mode == NewTaskWorkspaceMode.LOCAL) {
                it.copy(workspaceMode = mode, selectedBranch = null, worktreePath = null)
            } else {
                it.copy(workspaceMode = mode)
            }
        }
    }

    fun setStartFromOrigin(requestId: String, value: Boolean) {
        store.update(requestId) { it.copy(startFromOrigin = value) }
    }

    fun setText(requestId: String, text: String) {
        store.update(requestId) { it.copy(text = text) }
    }

    fun setSelection(requestId: String, selection: ComposerSelection) {
        store.update(requestId) { it.copy(selection = selection) }
    }

    fun addAttachment(requestId: String, name: String, kind: AttachmentKind, sizeLabel: String) {
        store.update(requestId) {
            it.copy(
                attachments = it.attachments + ComposerAttachment("draft-attachment-${it.nextAttachmentSeq}", name, kind, sizeLabel),
                nextAttachmentSeq = it.nextAttachmentSeq + 1,
            )
        }
    }

    fun removeAttachment(requestId: String, attachmentId: String) {
        store.update(requestId) { state -> state.copy(attachments = state.attachments.filterNot { it.id == attachmentId }) }
    }

    fun consumeNotice(requestId: String) {
        store.update(requestId) { it.copy(pendingNotice = null) }
    }

    /**
     * RN NewTaskBranchPickerRouteScreen.selectBranch: a local draft checks the branch out first; a failure
     * keeps the old branch and returns the message for "Could not switch branch".
     */
    suspend fun selectBranch(requestId: String, project: NewTaskProject, branch: NewTaskBranch): String? {
        val mode = store.get(requestId).workspaceMode
        val chosen = if (shouldCheckoutNewTaskBranch(branch, mode)) {
            when (val result = coreClient.checkoutNewTaskBranch(project.environmentId, project.id, branch.name)) {
                is CoreValueResult.Failure -> return result.message.ifBlank { "The branch could not be checked out." }
                is CoreValueResult.Success -> result.value
            }
        } else {
            branch
        }
        store.update(requestId) {
            it.copy(
                selectedBranch = chosen.name,
                worktreePath = newTaskBranchWorktreePath(mode, project.workspaceRoot, chosen.worktreePath),
            )
        }
        return null
    }

    /** Whether a checkout started by [checkoutBranch] is still running. */
    fun isCheckingOut(requestId: String): Boolean =
        store.get(requestId).branchCheckout is BranchCheckout.Running && store.isRunning(checkoutKey(requestId))

    /**
     * Starts [selectBranch] in the flow's scope, so leaving the picker cannot cancel it after Git changed
     * (RN guards removal and saves the result, NewTaskContextPickerScreens.tsx:419-463). The outcome lands in
     * [NewTaskDraftState.branchCheckout]; a second request while one runs is ignored.
     */
    fun checkoutBranch(requestId: String, project: NewTaskProject, branch: NewTaskBranch) {
        if (isCheckingOut(requestId)) return
        store.update(requestId) { it.copy(branchCheckout = BranchCheckout.Running(branch.name)) }
        store.track(checkoutKey(requestId), scope.launch {
            val error = selectBranch(requestId, project, branch)
            store.update(requestId) {
                it.copy(branchCheckout = if (error == null) BranchCheckout.Done(it.selectedBranch ?: branch.name) else BranchCheckout.Failed(error))
            }
        })
    }

    fun consumeCheckout(requestId: String) {
        store.update(requestId) { it.copy(branchCheckout = null) }
    }

    /** Whether a send started by [send] is still running. */
    fun isSending(requestId: String): Boolean = store.get(requestId).submitting && store.isRunning(sendKey(requestId))

    /** Starts [start] in the flow's scope; the outcome lands in [NewTaskDraftState.startResult]. */
    fun send(requestId: String, project: NewTaskProject) {
        if (isSending(requestId)) return
        store.track(sendKey(requestId), scope.launch { start(requestId, project) })
    }

    /** The thread is open: the draft is done (RN clearComposerDraftContent after the send). */
    fun finishStart(requestId: String) {
        store.remove(requestId)
    }

    fun consumeStartResult(requestId: String) {
        store.update(requestId) { it.copy(startResult = null) }
    }

    private fun checkoutKey(requestId: String) = "checkout:$requestId"

    private fun sendKey(requestId: String) = "send:$requestId"

    /** RN handleStart (NewTaskDraftScreen.tsx:798-960): sends the first message and creates the thread. */
    suspend fun start(requestId: String, project: NewTaskProject): NewTaskStartOutcome {
        val state = store.get(requestId)
        val selection = state.selection ?: return NewTaskStartOutcome.Ignored
        val text = state.text.trim()
        val branch = state.effectiveBranch
        if (state.submitting || (text.isEmpty() && state.attachments.isEmpty())) return NewTaskStartOutcome.Ignored
        if (newTaskSetupBlockReason(false, state.workspaceMode, branch, project.isGitRepo) != null) {
            return NewTaskStartOutcome.Ignored
        }
        store.update(requestId) { it.copy(submitting = true) }
        val result = coreClient.startNewTask(
            NewTaskStartRequest(
                requestId = requestId,
                environmentId = project.environmentId,
                projectId = project.id,
                workspaceRoot = project.workspaceRoot,
                workspaceMode = state.workspaceMode,
                branch = branch,
                worktreePath = state.worktreePath,
                startFromOrigin = state.startFromOrigin,
                selection = selection,
                text = text,
                attachments = state.attachments,
            ),
        )
        return when (result) {
            is CoreValueResult.Failure -> {
                val refused = NewTaskStartOutcome.Refused(
                    "Could not queue task",
                    result.message.ifBlank { "The task could not be saved to the outbox." },
                )
                store.update(requestId) { it.copy(submitting = false, startResult = refused) }
                refused
            }
            is CoreValueResult.Success -> {
                val started = NewTaskStartOutcome.Started(GoatThreadRef(result.value.environmentId, result.value.threadId))
                store.update(requestId) { it.copy(submitting = false, startResult = started) }
                started
            }
        }
    }
}
