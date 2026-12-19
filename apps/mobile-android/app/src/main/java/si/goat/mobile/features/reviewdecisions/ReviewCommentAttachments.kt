package si.goat.mobile.features.reviewdecisions

import java.util.UUID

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

/** Releases sheet-owned image files when removed or dismissed without submitting. */
fun interface ReviewCommentAttachmentReleaser {
    fun release(attachments: List<ReviewCommentImageAttachment>)

    companion object {
        val NoOp = ReviewCommentAttachmentReleaser { _ -> }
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
