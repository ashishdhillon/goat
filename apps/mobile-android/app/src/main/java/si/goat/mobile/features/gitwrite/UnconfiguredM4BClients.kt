package si.goat.mobile.features.gitwrite

import si.goat.mobile.features.liveview.LiveViewAccessMode
import si.goat.mobile.features.liveview.LiveViewClient
import si.goat.mobile.features.liveview.LiveViewFrameTelemetryInput
import si.goat.mobile.features.liveview.LiveViewInputAction
import si.goat.mobile.features.liveview.LiveViewSession
import si.goat.mobile.features.liveview.LiveViewSessionStatus
import si.goat.mobile.features.liveview.LiveViewTargetKind
import si.goat.mobile.features.liveview.PrivacyCurtainState
import si.goat.mobile.features.liveview.ValidatedLiveViewInput
import si.goat.mobile.features.mediastudio.MediaAsset
import si.goat.mobile.features.mediastudio.MediaAssetKind
import si.goat.mobile.features.mediastudio.MediaDeletePlan
import si.goat.mobile.features.mediastudio.MediaGalleryFilter
import si.goat.mobile.features.mediastudio.MediaGenerationJob
import si.goat.mobile.features.mediastudio.MediaJobStatus
import si.goat.mobile.features.mediastudio.MediaPreviewCacheStats
import si.goat.mobile.features.mediastudio.MediaStudioClient
import si.goat.mobile.features.mediastudio.MediaStudioSnapshot
import si.goat.mobile.features.memory.MemoryClient
import si.goat.mobile.features.memory.MemorySnapshot
import si.goat.mobile.features.memory.PendingMemoryMutation
import si.goat.mobile.features.notes.NoteConflictOutcome
import si.goat.mobile.features.notes.NoteConflictResolution
import si.goat.mobile.features.notes.NoteItemKind
import si.goat.mobile.features.notes.NoteRecord
import si.goat.mobile.features.notes.NotesClient
import si.goat.mobile.features.settings.M4CCutoverGateProvider
import si.goat.mobile.features.settings.M4CCutoverGateStatus

/**
 * Honest fail-closed Release M4-B parity clients gated behind startup cutover (1:1 mirror of
 * iOS SSOT `UnconfiguredM4BClients.swift`). Never fabricates preview fixtures outside DEBUG.
 */
class UnconfiguredM4BException(message: String) : IllegalStateException(message)

private suspend fun failUnconfiguredM4B(
    cutoverGate: M4CCutoverGateProvider?,
    domain: String,
): Nothing {
    if (cutoverGate != null) {
        when (val status = cutoverGate.evaluate("opening $domain")) {
            M4CCutoverGateStatus.Allowed -> Unit
            is M4CCutoverGateStatus.Blocked -> throw UnconfiguredM4BException(status.reason)
        }
    }
    throw UnconfiguredM4BException("$domain requires an active GOAT 2 host connection.")
}

class UnconfiguredGitWriteClient(
    private val cutoverGate: M4CCutoverGateProvider? = null,
) : GitWriteClient {
    override suspend fun loadSnapshot(): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun stage(paths: List<String>): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun unstage(paths: List<String>): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun commit(draft: GitCommitDraft): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun checkoutBranch(name: String): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun createBranch(name: String, baseRef: String?, checkout: Boolean): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun switchWorktree(path: String): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun createWorktree(branch: String, worktreePath: String, baseRef: String?): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun requestConfirmation(action: GitWriteAction, targets: List<String>, nowMs: Long): GitConfirmationChallenge = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun discardChanges(paths: List<String>, confirmationToken: String?, nowMs: Long): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
    override suspend fun stash(message: String?, includeUntracked: Boolean, confirmationToken: String?, nowMs: Long): GitRepoSnapshot = failUnconfiguredM4B(cutoverGate, "Git Write")
}

class UnconfiguredNotesClient(
    private val cutoverGate: M4CCutoverGateProvider? = null,
) : NotesClient {
    override suspend fun loadCatalog(): List<NoteRecord> = failUnconfiguredM4B(cutoverGate, "Notes")
    override suspend fun createNote(kind: NoteItemKind, title: String, body: String, tags: List<String>, nowMs: Long): NoteRecord = failUnconfiguredM4B(cutoverGate, "Notes")
    override suspend fun saveNote(noteId: String, expectedVersion: Long, title: String, body: String, tags: List<String>, nowMs: Long): NoteRecord = failUnconfiguredM4B(cutoverGate, "Notes")
    override suspend fun upsertRemoteNote(record: NoteRecord): NoteRecord = failUnconfiguredM4B(cutoverGate, "Notes")
    override suspend fun resolveConflict(noteId: String, strategy: NoteConflictResolution, localTitle: String, localBody: String, localTags: List<String>, nowMs: Long): NoteConflictOutcome = failUnconfiguredM4B(cutoverGate, "Notes")
    override suspend fun deleteNote(noteId: String): Unit = failUnconfiguredM4B(cutoverGate, "Notes")
}

class UnconfiguredMemoryClient(
    private val cutoverGate: M4CCutoverGateProvider? = null,
) : MemoryClient {
    override suspend fun loadSnapshot(): MemorySnapshot = failUnconfiguredM4B(cutoverGate, "Memory")
    override suspend fun queueEdit(entryId: String, expectedRevision: String, title: String, content: String, tags: List<String>, nowMs: Long): PendingMemoryMutation = failUnconfiguredM4B(cutoverGate, "Memory")
    override suspend fun queueDelete(entryId: String, expectedRevision: String, reason: String?, nowMs: Long): PendingMemoryMutation = failUnconfiguredM4B(cutoverGate, "Memory")
    override suspend fun cancelMutation(mutationId: String): Unit = failUnconfiguredM4B(cutoverGate, "Memory")
    override suspend fun commitMutation(mutationId: String, nowMs: Long): MemorySnapshot = failUnconfiguredM4B(cutoverGate, "Memory")
    override suspend fun setIncompleteScan(incomplete: Boolean, reason: String?) = Unit
}

class UnconfiguredMediaStudioClient(
    private val cutoverGate: M4CCutoverGateProvider? = null,
) : MediaStudioClient {
    override suspend fun loadSnapshot(filter: MediaGalleryFilter): MediaStudioSnapshot = failUnconfiguredM4B(cutoverGate, "Media Studio")
    override suspend fun enqueueGenerationJob(provider: String, modelId: String, kind: MediaAssetKind, aspectRatio: String, prompt: String, nowMs: Long): MediaGenerationJob = failUnconfiguredM4B(cutoverGate, "Media Studio")
    override suspend fun updateJobProgress(jobId: String, nextStatus: MediaJobStatus, progressPercent: Int, outputAssetId: String?, errorMessage: String?, nowMs: Long): MediaGenerationJob = failUnconfiguredM4B(cutoverGate, "Media Studio")
    override suspend fun exportAsset(assetId: String, destination: String): MediaAsset = failUnconfiguredM4B(cutoverGate, "Media Studio")
    override suspend fun deleteAsset(assetId: String): MediaDeletePlan = failUnconfiguredM4B(cutoverGate, "Media Studio")
    override suspend fun previewCacheStats(): MediaPreviewCacheStats = failUnconfiguredM4B(cutoverGate, "Media Studio")
}

class UnconfiguredLiveViewClient(
    private val cutoverGate: M4CCutoverGateProvider? = null,
) : LiveViewClient {
    override suspend fun listSessions(): List<LiveViewSession> = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun openSession(sessionId: String, targetKind: LiveViewTargetKind, targetId: String, accessMode: LiveViewAccessMode): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun setSessionStatus(sessionId: String, status: LiveViewSessionStatus): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun setAccessMode(sessionId: String, mode: LiveViewAccessMode): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun setPrivacyCurtain(sessionId: String, state: PrivacyCurtainState): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun ingestFrameTelemetry(sessionId: String, frame: LiveViewFrameTelemetryInput): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun acquireControl(sessionId: String, nowMs: Long, ttlMs: Long): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun releaseControl(sessionId: String): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun dispatchInput(sessionId: String, action: LiveViewInputAction, nowMs: Long): ValidatedLiveViewInput = failUnconfiguredM4B(cutoverGate, "Live View")
    override suspend fun emergencyStop(sessionId: String): LiveViewSession = failUnconfiguredM4B(cutoverGate, "Live View")
}

fun M4BParityClients.Companion.unconfigured(
    cutoverGate: M4CCutoverGateProvider? = null,
): M4BParityClients = M4BParityClients(
    gitWrite = UnconfiguredGitWriteClient(cutoverGate),
    notes = UnconfiguredNotesClient(cutoverGate),
    memory = UnconfiguredMemoryClient(cutoverGate),
    mediaStudio = UnconfiguredMediaStudioClient(cutoverGate),
    liveView = UnconfiguredLiveViewClient(cutoverGate),
)
