package si.goat.mobile.features.reviewdecisions

import android.content.Context
import android.net.Uri
import java.io.File
import java.net.URI
import java.util.UUID
import java.util.concurrent.CopyOnWriteArraySet
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Attachment limits and validation policy for inline review comment images.
 *
 * RN truth:
 * - packages/contracts/src/chatAttachment.ts:14-30 (`PROVIDER_SEND_TURN_MAX_ATTACHMENTS`,
 *   `PROVIDER_SEND_TURN_MAX_IMAGE_BYTES`, `PROVIDER_SEND_TURN_SUPPORTED_IMAGE_MIME_TYPES`)
 * - apps/mobile/src/lib/composerImages.ts:1038-1234,1389-1492 (`pickLibraryMedia`,
 *   `convertPastedImagesToAttachmentsNow`)
 * - apps/mobile/src/features/review/ReviewCommentComposerSheet.tsx:116-130,174-220
 * - apps/mobile/src/state/thread-draft-review.ts:34-43 (`appendReviewCommentToDraft`)
 */
const val REVIEW_COMMENT_MAX_ATTACHMENTS = 100
const val REVIEW_COMMENT_MAX_IMAGE_BYTES = 10L * 1024L * 1024L
const val REVIEW_COMMENT_PASTE_ALERT_TITLE = "Could not paste image"
const val REVIEW_COMMENT_ATTACHMENT_DIR = "review-comment-attachments"

val REVIEW_COMMENT_SUPPORTED_IMAGE_MIME_TYPES: Set<String> = setOf(
    "image/gif",
    "image/jpeg",
    "image/png",
    "image/webp",
)

data class ReviewCommentImageAttachment(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val mimeType: String,
    val sizeBytes: Long,
    val fileUri: String,
    val previewUri: String = fileUri,
)

data class ReviewCommentAttachmentValidation(
    val accepted: List<ReviewCommentImageAttachment>,
    val rejected: List<ReviewCommentImageAttachment>,
    val error: String?,
)

data class ReviewCommentAttachmentCommit(
    val attachments: List<ReviewCommentImageAttachment>,
    val rejected: List<ReviewCommentImageAttachment>,
    val overflowError: String?,
)

/**
 * Releases sheet-owned image files when removed, rejected, or dismissed without submitting.
 * RN truth: apps/mobile/src/features/review/ReviewCommentComposerSheet.tsx:44-48,105-128,336-342.
 */
fun interface ReviewCommentAttachmentReleaser {
    fun release(attachments: List<ReviewCommentImageAttachment>)
}

/**
 * Production [ReviewCommentAttachmentReleaser] that deletes only app-owned local files under
 * the application's cache or files directories, never touching user-owned originals or external
 * `content://` URIs.
 *
 * RN truth:
 * - apps/mobile/src/features/review/ReviewCommentComposerSheet.tsx:44-48,105-128,336-342
 * - apps/mobile/src/lib/composerAttachmentFiles.ts:35-63,103-125
 */
class AppOwnedReviewAttachmentReleaser(
    private val ownedRootsProvider: () -> List<File>,
) : ReviewCommentAttachmentReleaser {
    constructor(ownedRoots: List<File>) : this({ ownedRoots })

    constructor(context: Context) : this(
        listOfNotNull(
            context.applicationContext.cacheDir,
            context.applicationContext.filesDir,
        ),
    ) {
        registerAppDirectories(context)
    }

    override fun release(attachments: List<ReviewCommentImageAttachment>) {
        if (attachments.isEmpty()) return
        val canonicalRoots = canonicalOwnedRoots()
        if (canonicalRoots.isEmpty()) return
        val uris = LinkedHashSet<String>()
        for (attachment in attachments) {
            if (attachment.fileUri.isNotBlank()) uris += attachment.fileUri
            if (attachment.previewUri.isNotBlank()) uris += attachment.previewUri
        }
        for (uriString in uris) {
            deleteOwnedFile(uriString, canonicalRoots)
        }
    }

    private fun canonicalOwnedRoots(): List<String> =
        ownedRootsProvider().mapNotNull { dir ->
            runCatching { dir.canonicalFile.path.trimEnd(File.separatorChar) + File.separator }
                .getOrNull()
        }.distinct()

    private fun deleteOwnedFile(uriString: String, canonicalRoots: List<String>) {
        val candidate = parseLocalFileUri(uriString) ?: return
        val canonicalFile = runCatching { candidate.canonicalFile }.getOrNull() ?: return
        val canonicalPath = canonicalFile.path
        val insideOwnedRoot = canonicalRoots.any { rootPrefix -> canonicalPath.startsWith(rootPrefix) }
        if (!insideOwnedRoot) return
        if (!canonicalFile.isFile) return
        runCatching { canonicalFile.delete() }
    }

    companion object {
        private val registeredDirs = CopyOnWriteArraySet<File>()

        /** Records the app's cache and files directories for production cleanup. */
        fun registerAppDirectories(context: Context) {
            val appContext = context.applicationContext ?: context
            appContext.cacheDir?.let(registeredDirs::add)
            appContext.filesDir?.let(registeredDirs::add)
        }

        internal fun resetRegisteredDirectoriesForTest() {
            registeredDirs.clear()
        }

        /**
         * Production releaser targeting the app's registered cache/files directories.
         * Destinations construct and pass `AppOwnedReviewAttachmentReleaser(context)` directly.
         */
        fun forRegisteredAppDirectories(): ReviewCommentAttachmentReleaser =
            AppOwnedReviewAttachmentReleaser { registeredDirs.toList() }

        /**
         * Parses only `file://` URIs without host, query, fragment, NUL, backslash, or `..` segments.
         * RN: apps/mobile/src/lib/composerAttachmentFiles.ts:35-49.
         */
        internal fun parseLocalFileUri(uriString: String): File? {
            val parsed = runCatching { URI(uriString) }.getOrNull() ?: return null
            if (!parsed.scheme.equals("file", ignoreCase = true)) return null
            if (!parsed.authority.isNullOrEmpty() || parsed.rawQuery != null || parsed.rawFragment != null) {
                return null
            }
            val path = parsed.path ?: return null
            if (path.isEmpty() || '\u0000' in path || '\\' in path) return null
            if (path.split('/').any { it == ".." }) return null
            return File(path)
        }
    }
}

/**
 * Copies picked or pasted image streams into an app-owned cache directory so the sheet owns its
 * temporary files and [AppOwnedReviewAttachmentReleaser] can delete them without touching user
 * originals (RN: apps/mobile/src/lib/composerImages.ts, composerAttachmentFiles.ts).
 */
object ReviewCommentAttachmentStorage {
    suspend fun stageUriToCache(
        context: Context,
        sourceUri: Uri,
        attachmentId: String,
        displayName: String,
        maxBytes: Long = REVIEW_COMMENT_MAX_IMAGE_BYTES,
        dispatcher: CoroutineDispatcher = Dispatchers.IO,
    ): String? = withContext(dispatcher) {
        val appContext = context.applicationContext ?: context
        AppOwnedReviewAttachmentReleaser.registerAppDirectories(appContext)
        val appCache = appContext.cacheDir ?: return@withContext null
        val dir = File(appCache, REVIEW_COMMENT_ATTACHMENT_DIR)
        if (!dir.exists() && !dir.mkdirs()) return@withContext null
        val safeName = displayName
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .takeLast(64)
            .ifBlank { "image.jpg" }
        val safeId = attachmentId.replace(Regex("[^A-Za-z0-9._-]"), "_").take(48)
        val dest = File(dir, "${UUID.randomUUID()}-$safeId-$safeName")
        runCatching {
            val input = appContext.contentResolver.openInputStream(sourceUri) ?: return@runCatching null
            var total = 0L
            input.use { stream ->
                dest.outputStream().use { out ->
                    val buffer = ByteArray(16 * 1024)
                    while (true) {
                        val read = stream.read(buffer)
                        if (read <= 0) break
                        total += read.toLong()
                        if (total > maxBytes) {
                            out.close()
                            dest.delete()
                            return@runCatching null
                        }
                        out.write(buffer, 0, read)
                    }
                }
            }
            if (total <= 0L) {
                dest.delete()
                return@runCatching null
            }
            Uri.fromFile(dest).toString()
        }.onFailure {
            dest.delete()
        }.getOrNull()
    }
}

object ReviewCommentAttachmentPolicy {
    fun isSupportedImageMimeType(mimeType: String): Boolean =
        mimeType.trim().lowercase() in REVIEW_COMMENT_SUPPORTED_IMAGE_MIME_TYPES

    /**
     * Validates images chosen from the system photo picker.
     * RN: apps/mobile/src/lib/composerImages.ts:1038-1234.
     */
    fun validatePickedImages(
        candidates: List<ReviewCommentImageAttachment>,
        existingCount: Int,
    ): ReviewCommentAttachmentValidation {
        val remainingSlots = REVIEW_COMMENT_MAX_ATTACHMENTS - existingCount
        if (remainingSlots <= 0) {
            return ReviewCommentAttachmentValidation(
                accepted = emptyList(),
                rejected = candidates,
                error = "You can attach up to $REVIEW_COMMENT_MAX_ATTACHMENTS attachments per message.",
            )
        }
        val accepted = mutableListOf<ReviewCommentImageAttachment>()
        val rejected = mutableListOf<ReviewCommentImageAttachment>()
        var error: String? = null
        for (candidate in candidates) {
            if (accepted.size >= remainingSlots) {
                rejected += candidate
                error = "You can attach up to $REVIEW_COMMENT_MAX_ATTACHMENTS attachments per message."
                continue
            }
            val mime = candidate.mimeType.trim().lowercase()
            val name = candidate.name.trim().ifEmpty { "image" }
            when {
                !mime.startsWith("image/") -> {
                    rejected += candidate
                    error = "Unsupported file type for '$name'."
                }
                candidate.sizeBytes <= 0L -> {
                    rejected += candidate
                    error = "Failed to read '$name'."
                }
                candidate.sizeBytes > REVIEW_COMMENT_MAX_IMAGE_BYTES -> {
                    rejected += candidate
                    error = "'$name' exceeds the 10 MB attachment limit."
                }
                else -> accepted += candidate.copy(name = name, mimeType = mime)
            }
        }
        return ReviewCommentAttachmentValidation(accepted = accepted, rejected = rejected, error = error)
    }

    /**
     * Validates images pasted into the comment input via rich-content paste.
     * RN: apps/mobile/src/lib/composerImages.ts:1389-1492,
     * ReviewCommentComposerSheet.tsx:174-191.
     */
    fun validatePastedImages(
        candidates: List<ReviewCommentImageAttachment>,
        existingCount: Int,
    ): ReviewCommentAttachmentValidation {
        val remainingSlots = (REVIEW_COMMENT_MAX_ATTACHMENTS - existingCount).coerceAtLeast(0)
        val accepted = mutableListOf<ReviewCommentImageAttachment>()
        val rejected = mutableListOf<ReviewCommentImageAttachment>()
        var error: String? = null
        candidates.forEachIndexed { index, candidate ->
            if (index >= remainingSlots) {
                rejected += candidate
                return@forEachIndexed
            }
            val mime = candidate.mimeType.trim().lowercase()
            when {
                !mime.startsWith("image/") || candidate.sizeBytes <= 0L -> {
                    rejected += candidate
                    error = "Could not read a pasted image."
                }
                candidate.sizeBytes > REVIEW_COMMENT_MAX_IMAGE_BYTES -> {
                    rejected += candidate
                    error = "A pasted image exceeds the 10 MB attachment limit."
                }
                else -> accepted += candidate.copy(mimeType = mime)
            }
        }
        return ReviewCommentAttachmentValidation(accepted = accepted, rejected = rejected, error = error)
    }

    /**
     * Appends comment attachments into the thread composer insertion, enforcing the combined
     * message cap. RN: apps/mobile/src/state/thread-draft-review.ts:34-43.
     */
    fun appendToComposer(
        existing: List<ReviewCommentImageAttachment>,
        incoming: List<ReviewCommentImageAttachment>,
    ): ReviewCommentAttachmentCommit {
        if (incoming.isEmpty()) {
            return ReviewCommentAttachmentCommit(existing, emptyList(), overflowError = null)
        }
        val remaining = (REVIEW_COMMENT_MAX_ATTACHMENTS - existing.size).coerceAtLeast(0)
        val accepted = incoming.take(remaining)
        val rejected = incoming.drop(remaining)
        val overflowError = if (rejected.isNotEmpty()) {
            val count = rejected.size
            val verb = if (count == 1) " was" else "s were"
            "$count comment attachment$verb not added. Messages can contain at most $REVIEW_COMMENT_MAX_ATTACHMENTS attachments."
        } else {
            null
        }
        return ReviewCommentAttachmentCommit(
            attachments = existing + accepted,
            rejected = rejected,
            overflowError = overflowError,
        )
    }
}
